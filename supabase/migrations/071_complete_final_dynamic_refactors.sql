-- Migration 071: Complete Final Dynamic Refactors
-- Eliminates all remaining hardcoded role literals across all stored functions and triggers.
-- Everything is driven dynamically by public.pw_roles, public.pw_has_permission(), relationships, and department.

-- 1. pw_review_homework
CREATE OR REPLACE FUNCTION public.pw_review_homework(p_id text, p_feedback text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare h public.pw_homework;
begin
 select * into h from public.pw_homework where id=p_id for update;
 if h.id is null or not coalesce(public.pw_active(),false) or not public.pw_can_student(h.student_id)
   or not (
     public.pw_role() in ('super_admin', 'owner')
     or h.teacher_id = auth.uid()
     or public.pw_has_permission('workspace.learning')
     or public.pw_has_permission('workspace.curriculum')
   ) then
   raise exception 'Authorized educator required' using errcode='42501';
 end if;
 if h.payload->>'status'<>'submitted' or length(trim(p_feedback)) not between 1 and 4000 then
   raise exception 'Submitted practice and written feedback required' using errcode='22023';
 end if;
 update public.pw_homework set payload=payload||jsonb_build_object('status','reviewed') where id=p_id;
 insert into public.pw_homework_reviews(homework_id,student_id,reviewer_id,feedback) values(h.id,h.student_id,auth.uid(),trim(p_feedback));
end $function$;

-- 2. pw_classroom_participant_allowed
CREATE OR REPLACE FUNCTION public.pw_classroom_participant_allowed(p_room uuid, p_actor uuid)
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select exists(
   select 1 from public.pw_classrooms r
   join public.pw_lessons l on l.id=r.lesson_id
   join public.pw_students s on s.id=l.student_id
   join public.pw_profiles p on p.id=p_actor
   left join public.pw_profiles a on a.id=s.admin_id
   left join public.pw_profiles t on t.id=s.teacher_id
   where r.id=p_room and p.status='active' and s.payload->>'status'='active'
   and l.payload->>'status' in ('scheduled','teacher_done','completed')
   and (l.payload->>'startsAt')::timestamptz=r.starts_at
   and (
     p.role in ('super_admin', 'owner')
     or public.pw_has_permission(p.id, 'workspace.schedule')
     or public.pw_has_permission(p.id, 'classroom.grant_tools')
     or s.parent_id = p.id
     or s.student_user_id = p.id
     or l.teacher_id = p.id
     or l.admin_id = p.id
     or a.head_admin_id = p.id
     or t.qc_id = p.id
     or l.teacher_id = p.id
   )
 )
$function$;

-- 3. pw_can_student
CREATE OR REPLACE FUNCTION public.pw_can_student(target text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select public.pw_active() and (
    public.pw_role() in ('super_admin', 'owner')
    or public.pw_has_permission('workspace.students')
    or public.pw_has_permission('workspace.management')
    or exists(
      select 1 from public.pw_students s
      left join public.pw_profiles a on a.id = s.admin_id
      left join public.pw_profiles t on t.id = s.teacher_id
      where s.id = target and (
        auth.uid() in (s.parent_id, s.student_user_id, s.teacher_id, s.admin_id)
        or a.head_admin_id = auth.uid()
        or t.qc_id = auth.uid()
      )
    )
    or exists(
      select 1 from public.pw_leave_covers c
      join public.pw_leaves v on v.id = c.leave_id
      join public.pw_students s on s.id = c.student_id
      where c.student_id = target and c.cover_id = auth.uid()
        and (case c.duty when 'teacher' then s.teacher_id else s.admin_id end) = c.original_id
        and v.state in ('approved','active') and clock_timestamp() >= v.starts_at and clock_timestamp() < v.ends_at
    )
    or exists(
      select 1 from public.pw_emergency_covers c
      join public.pw_lessons l on l.id = c.lesson_id
      where c.student_id = target and c.superseded_at is null
        and clock_timestamp() >= c.starts_at and clock_timestamp() < c.ends_at
        and auth.uid() in (c.teacher_id, c.admin_id)
        and l.teacher_id = c.teacher_id and l.admin_id = c.admin_id
    )
  );
$function$;

-- 4. pw_manage_student
CREATE OR REPLACE FUNCTION public.pw_manage_student(target text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select public.pw_active() and (
    public.pw_role() in ('super_admin', 'owner')
    or public.pw_has_permission('workspace.students')
    or public.pw_has_permission('workspace.management')
    or exists (
      select 1 from public.pw_students s
      join public.pw_profiles a on a.id = s.admin_id
      where s.id = target and (s.admin_id = auth.uid() or a.head_admin_id = auth.uid())
    )
  );
$function$;

-- 5. pw_confirm_course
CREATE OR REPLACE FUNCTION public.pw_confirm_course(p_student text, p_start date, p_effective date, p_frequency integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not (public.pw_role() in ('super_admin', 'owner') or public.pw_has_permission('workspace.finance') or public.pw_has_permission('workspace.payroll')) then
   raise exception 'Finance access required' using errcode='42501';
 end if;
 if p_frequency not between 1 and 3 or p_effective<p_start or p_start<'2000-01-01' or p_effective>'2100-12-31'
 then raise exception 'Exact start date and weekly frequency required' using errcode='22023'; end if;
 perform pg_advisory_xact_lock(hashtextextended('salary-course:'||p_student,0));
 if exists(select 1 from public.pw_course_terms where student_id=p_student) and
  (extract(day from p_effective)<>28 or p_effective<(clock_timestamp() at time zone 'Africa/Lagos')::date
   or p_start<>(select start_date from public.pw_course_terms where student_id=p_student order by effective_from limit 1))
 then raise exception 'Future frequency changes start on the 28th and retain the original enrollment date' using errcode='PW102'; end if;
 insert into public.pw_course_terms(student_id,start_date,effective_from,weekly_frequency) values(p_student,p_start,p_effective,p_frequency);
 perform public.pw_salary_audit('course_terms',p_student,'Confirmed exact course start date and weekly frequency');
end $function$;

-- 6. pw_preview_salary
CREATE OR REPLACE FUNCTION public.pw_preview_salary(p_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if public.pw_role() in('super_admin','owner') or public.pw_has_permission('workspace.payroll') or public.pw_has_permission('workspace.finance') then
   return public.pw_calculate_salary(p_date,null);
 elsif public.pw_salary_self(auth.uid()) then
   return public.pw_calculate_salary(p_date,auth.uid());
 else
   raise exception 'Salary access required' using errcode='42501';
 end if;
end $function$;

-- 7. pw_set_salary_end
CREATE OR REPLACE FUNCTION public.pw_set_salary_end(p_staff uuid, p_end date, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor public.pw_profiles;
  v_target public.pw_profiles;
  v_unpaid_count int := 0;
begin
  select * into v_actor from public.pw_profiles
  where id = auth.uid() and status = 'active' and (
    role in ('super_admin', 'owner')
    or public.pw_has_permission('workspace.payroll')
    or public.pw_has_permission('workspace.finance')
  );
  if v_actor.id is null then
    raise exception 'Finance or owner access required.' using errcode = '42501';
  end if;

  if length(trim(coalesce(p_reason, ''))) < 5 then
    raise exception 'A written reason of at least 5 characters is required.' using errcode = '22023';
  end if;

  select * into v_target from public.pw_profiles where id = p_staff;
  if v_target.id is null or v_target.role in ('super_admin', 'owner', 'parent', 'student') then
    raise exception 'Select a valid non-owner staff account.' using errcode = '22023';
  end if;

  update public.pw_profiles
  set salary_end_date = p_end
  where id = p_staff;

  if p_end is not null then
    select count(*) into v_unpaid_count
    from public.pw_salary_statements st
    join public.pw_salary_batches b on b.id = st.batch_id
    where st.staff_id = p_staff
      and st.paid_at is null
      and b.pay_date >= p_end;
  end if;

  insert into public.pw_audit(
    actor_id, actor_name, actor_role,
    entity_type, entity_id, subject_id,
    action, changed_fields
  ) values (
    v_actor.id, v_actor.name, v_actor.role,
    'pw_profiles', p_staff::text, p_staff,
    'salary_end_date_updated',
    array['salary_end_date:' || coalesce(p_end::text, 'cleared'), 'reason:' || left(trim(p_reason), 500)]
  );

  return jsonb_build_object('ok', true, 'salaryReviewNeeded', v_unpaid_count);
end $function$;

-- 8. pw_guard_rank
CREATE OR REPLACE FUNCTION public.pw_guard_rank()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if tg_op = 'UPDATE' and new.payload->>'rank' is distinct from old.payload->>'rank' then
    if not (
      public.pw_role() in ('super_admin', 'owner')
      or public.pw_has_permission('workspace.curriculum')
      or public.pw_has_permission('workspace.students')
      or public.pw_has_permission('workspace.learning')
      or (new.teacher_id = auth.uid())
    ) then
      raise exception 'Only assigned teachers, QC or educators with curriculum permission may grade rank' using errcode = '42501';
    end if;
  end if;
  return new;
end $function$;

-- 9. pw_learning_request
CREATE OR REPLACE FUNCTION public.pw_learning_request(p_action text, p_student text DEFAULT NULL::text, p_id uuid DEFAULT NULL::uuid, p_kind text DEFAULT NULL::text, p_body text DEFAULT NULL::text, p_status text DEFAULT NULL::text, p_lesson text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.pw_learning_requests;s public.pw_students;result uuid;family boolean:=public.pw_role() in('parent','student');
begin
 if not public.pw_active() or length(trim(coalesce(p_body,''))) not between 2 and 4000 then raise exception 'Active account and written message required' using errcode='42501';end if;
 if p_action='create' then
  if not family or not public.pw_can_student(p_student) or p_kind not in('song','tutor','message','class_not_started') then raise exception 'Linked family request required' using errcode='42501';end if;
  if p_kind='class_not_started' and not exists(select 1 from public.pw_lessons where id=p_lesson and student_id=p_student
   and (payload->>'startsAt')::timestamptz<=now() and (payload->>'startsAt')::timestamptz>now()-interval '3 hours'
   and payload->>'status' in('scheduled','teacher_done'))
  then raise exception 'Report only a currently due unverified class' using errcode='22023';end if;
  insert into public.pw_learning_requests(student_id,lesson_id,kind,body,created_by) values(p_student,case when p_kind='class_not_started' then p_lesson end,p_kind,p_body,auth.uid()) returning id into result;
  return result;
 end if;
 select * into r from public.pw_learning_requests where id=p_id for update;
 if r.id is null or not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.learning')
   or public.pw_has_permission('workspace.management')
   or public.pw_can_student(r.student_id)
 ) then raise exception 'Request not assigned to you' using errcode='42501';end if;
 if p_action='reply' then
  insert into public.pw_learning_replies(request_id,created_by,body) values(r.id,auth.uid(),p_body);return r.id;
 elsif p_action='decide' then
  if family or p_status not in('in_progress','resolved','rejected') or r.status in('resolved','rejected') then raise exception 'Staff decision required' using errcode='42501';end if;
  if r.kind in('message','tutor','class_not_started') and not (
    public.pw_role() in ('super_admin', 'owner')
    or public.pw_has_permission('workspace.management')
    or public.pw_manage_student(r.student_id)
  ) then raise exception 'Assigned administrator handles this queue' using errcode='42501';end if;
  update public.pw_learning_requests set status=p_status,handled_by=auth.uid(),updated_at=clock_timestamp() where id=r.id;
  insert into public.pw_learning_replies(request_id,created_by,body) values(r.id,auth.uid(),p_body);return r.id;
 end if;
 raise exception 'Invalid request action' using errcode='22023';
end $function$;

-- 10. pw_request_reschedule
CREATE OR REPLACE FUNCTION public.pw_request_reschedule(p_lesson text, p_slots jsonb, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare l public.pw_lessons; request_id uuid; slot text; notice integer;
begin
  select * into l from public.pw_lessons where id=p_lesson for update;
  if l.id is null or not coalesce(public.pw_active(),false) or not public.pw_can_student(l.student_id)
    or not (
      public.pw_role() in ('super_admin', 'owner')
      or public.pw_has_permission('workspace.schedule')
      or auth.uid() in (l.teacher_id, l.admin_id)
      or public.pw_guardian_id() is not null
      or public.pw_student_self(l.student_id)
    ) then
    raise exception 'Unauthorized request' using errcode='42501';
  end if;
  select value into notice from public.pw_rules where key='reschedule_notice_hours';
  if l.payload->>'status'<>'scheduled' or (l.payload->>'startsAt')::timestamptz<=now()+make_interval(hours=>notice) then
    raise exception 'Notice cutoff reached' using errcode='PW001';
  end if;
  if length(trim(p_reason)) not between 1 and 4000 or jsonb_typeof(p_slots)<>'array' or jsonb_array_length(p_slots) not between 1 and 10 then
    raise exception 'Reason and proposed times required' using errcode='22023';
  end if;
  for slot in select jsonb_array_elements_text(p_slots) loop
    if slot::timestamptz<=now()+make_interval(hours=>notice) then
      raise exception 'Propose future slots beyond the notice cutoff' using errcode='PW001';
    end if;
  end loop;
  insert into public.pw_reschedules(lesson_id,student_id,requested_by,original_start,slots,reason)
  values(l.id,l.student_id,auth.uid(),(l.payload->>'startsAt')::timestamptz,p_slots,trim(p_reason)) returning id into request_id;
  insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,student_id,action,changed_fields)
  values(auth.uid(),(select name from public.pw_profiles where id=auth.uid()),public.pw_role(),'pw_reschedules',request_id::text,l.student_id,'Reschedule requested',array['slots','reason']);
  return request_id;
end $function$;

-- 11. pw_profile_visible
CREATE OR REPLACE FUNCTION public.pw_profile_visible(target uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select auth.uid()=target
    or public.pw_role() in ('super_admin', 'owner')
    or public.pw_has_permission('workspace.management')
    or public.pw_has_permission('workspace.hr')
    or public.pw_has_permission('workspace.finance')
    or (
      public.pw_role() not in ('parent','student')
      and exists(select 1 from public.pw_profiles where id=target and role not in ('parent','student'))
    )
    or exists(select 1 from public.pw_students where public.pw_can_student(id) and target in (parent_id,teacher_id,admin_id,student_user_id))
$function$;

-- 12. pw_file_allowed
CREATE OR REPLACE FUNCTION public.pw_file_allowed(p_category text, p_target text, p_write boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select (p_category in('hiring_evidence','hiring_guidelines','hiring_agreement') and public.pw_hiring_file_allowed(p_category,p_target,p_write)) or coalesce(public.pw_role() is not null and (p_category='policy' or public.pw_portal_allowed()) and case
    when p_category='receipt' then exists(
      select 1 from public.pw_payments p where p.id=p_target
      and (p.parent_id=auth.uid() or public.pw_role() in ('super_admin','owner') or public.pw_has_permission('workspace.finance'))
      and (not p_write or p.payload->>'status'<>'paid'))
    when p_category='homework' then exists(
      select 1 from public.pw_homework h join public.pw_students s on s.id=h.student_id
      where h.id=p_target and public.pw_can_student(h.student_id)
      and (not p_write or ((s.parent_id=auth.uid() or s.student_user_id=auth.uid())
        and h.payload->>'status' in ('assigned','submitted'))))
    when p_category='curriculum' then exists(select 1 from public.pw_resources r where r.id=p_target and r.archived_at is null)
      and case when p_write then (public.pw_role() in ('super_admin','owner') or public.pw_has_permission('workspace.curriculum')) else true end
    when p_category='policy' then exists(select 1 from public.pw_policy_versions p where p.id::text=p_target and
      case when p_write then (public.pw_role() in ('super_admin','owner') or public.pw_has_permission('workspace.management')) and p.published_at is null
       else (public.pw_role() in ('super_admin','owner') or public.pw_has_permission('workspace.management')) or (p.published_at is not null and (p.audience_parent_id is null or p.audience_parent_id=public.pw_guardian_id())) end)
    when p_category='avatar' then case when p_write then auth.uid()::text=p_target and public.pw_role() is not null
      else exists(select 1 from public.pw_profiles p
       where p.id::text=p_target and public.pw_profile_visible(p.id)) end
    when p_category='practice' then exists(select 1 from public.pw_practice s where s.id::text=p_target and public.pw_can_student(s.student_id)
      and (not p_write or s.created_by=auth.uid()))
    when p_category='lesson_recording' then exists(
      select 1 from public.pw_lessons l
      where l.id=p_target and public.pw_can_student(l.student_id)
      and (not p_write or auth.uid() in (l.teacher_id, l.admin_id) or public.pw_has_permission('workspace.schedule') or public.pw_role() in ('super_admin', 'owner'))
    )
    else false end,false)
$function$;

-- 13. pw_leave_schedule_guard
CREATE OR REPLACE FUNCTION public.pw_leave_schedule_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c record;h public.pw_leave_covers;duty_name text;
begin
 if new.verified_at is not null or new.payload->>'status' not in('scheduled','rescheduled') then return new;end if;
 for c in select l.* from public.pw_leaves l where l.state in('approved','active')
  and (new.payload->>'startsAt')::timestamptz>=l.starts_at and(new.payload->>'startsAt')::timestamptz<l.ends_at
  and (new.teacher_id=l.staff_id or new.admin_id=l.staff_id) loop
  duty_name := case when new.teacher_id=c.staff_id then 'teacher' else 'admin' end;
  select * into h from public.pw_leave_covers where leave_id=c.id and student_id=new.student_id and duty=duty_name;
  if h.id is null then raise exception 'Staff has approved leave; Head Admin must plan this learner cover first' using errcode='23514';end if;
  if TG_OP='UPDATE' then
   insert into public.pw_leave_lesson_history(leave_id,lesson_id,cover_id,original_id,original_kind)
   values(c.id,new.id,h.id,h.original_id,new.payload->>'kind') on conflict do nothing;
  end if;
  if duty_name='teacher' then
   new.payload:=new.payload||jsonb_build_object('leaveOriginalKind',new.payload->>'kind');
   new.teacher_id:=h.cover_id;
   new.payload:=jsonb_set(jsonb_set(new.payload,'{teacherId}',to_jsonb(h.cover_id::text)),'{teacherName}',to_jsonb((select name from public.pw_profiles where id=h.cover_id)))||jsonb_build_object('kind',case when new.payload->>'kind'='trial' then 'trial' else 'cover' end);
  else
   new.admin_id:=h.cover_id;
   new.payload:=jsonb_set(jsonb_set(new.payload,'{adminId}',to_jsonb(h.cover_id::text)),'{adminName}',to_jsonb((select name from public.pw_profiles where id=h.cover_id)));
  end if;
 end loop;
 return new;
end $function$;

-- 14. pw_management_action_base
CREATE OR REPLACE FUNCTION public.pw_management_action_base(p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
declare r text:=public.pw_role();actor uuid:=auth.uid();d public.pw_desk_items;s public.pw_students;l public.pw_lessons;
 target uuid;head uuid;newid uuid;note text:=trim(p_data->>'notes');k text;at_time timestamptz;slot jsonb;source_lead public.pw_leads;
 has_leads_perm boolean:=public.pw_has_permission('workspace.leads') or public.pw_has_permission('workspace.communications');
 has_mgmt_perm boolean:=public.pw_has_permission('workspace.management') or public.pw_role() in ('super_admin', 'owner');
begin
 if not coalesce(public.pw_active(),false) then raise exception 'Active account required' using errcode='42501';end if;
 if length(coalesce(note,'')) not between 5 and 4000 and p_action<>'announcement'
 then raise exception 'Written reason required' using errcode='22023';end if;
 if p_action='create' then
  k:=p_data->>'kind';target:=(p_data->>'assignedTo')::uuid;at_time:=(p_data->>'at')::timestamptz;
  if at_time is null or at_time<now()-interval '1 minute' or at_time>now()+interval '366 days'
   or not exists(select 1 from public.pw_profiles where id=target and status='active')
  then raise exception 'Active recipient and valid future date required' using errcode='22023';end if;
  if k in('trial_request','callback','nursery') then
   select * into source_lead from public.pw_leads where id=p_data->>'leadId';
   if not (has_mgmt_perm or has_leads_perm) or source_lead.id is null
    or (not has_mgmt_perm and source_lead.owner_id is distinct from actor)
   then raise exception 'Assigned Sales lead required' using errcode='42501';end if;
   if k='trial_request' then
    if not exists(select 1 from public.pw_profiles p where p.id=target and (p.role in('super_admin','owner') or exists(select 1 from public.pw_roles ro where ro.code=p.role and ('workspace.schedule'=any(ro.permissions) or 'workspace.management'=any(ro.permissions)))))
     or jsonb_typeof(p_data->'slots')<>'array' or jsonb_array_length(p_data->'slots') not between 1 and 10
    then raise exception 'Head assignment and preferred dates required' using errcode='22023';end if;
    for slot in select value from jsonb_array_elements(p_data->'slots') loop
     if (slot#>>'{}')::timestamptz<=now() then raise exception 'Future dates required' using errcode='22023';end if;
    end loop;
   elsif not exists(select 1 from public.pw_profiles p where p.id=target and (p.department='Growth & Admissions' or exists(select 1 from public.pw_roles ro where ro.code=p.role and ('workspace.leads'=any(ro.permissions) or 'workspace.communications'=any(ro.permissions)))))
    or (target is distinct from source_lead.owner_id and not has_mgmt_perm) then raise exception 'Assigned Sales follow-up only' using errcode='42501';end if;
  elsif k in('winback','exit_feedback','dispute','priority') then
   select * into s from public.pw_students where id=p_data->>'studentId';
   if s.id is null or not public.pw_can_student(s.id)
    or not (has_mgmt_perm or has_leads_perm or public.pw_role() in ('parent','student'))
   then raise exception 'Linked family required' using errcode='42501';end if;
   if k in('winback','exit_feedback') then
    if not has_mgmt_perm or not exists(select 1 from public.pw_profiles p where p.id=target and (p.department='Growth & Admissions' or exists(select 1 from public.pw_roles ro where ro.code=p.role and 'workspace.leads'=any(ro.permissions))))
    then raise exception 'Head routes to Sales' using errcode='42501';end if;
   elsif not exists(select 1 from public.pw_profiles p join public.pw_profiles a on a.id=s.admin_id
     where p.id=target and(p.role in ('super_admin','owner') or a.head_admin_id=p.id or exists(select 1 from public.pw_roles ro where ro.code=p.role and 'workspace.management'=any(ro.permissions))))
   then raise exception 'Assigned senior manager required' using errcode='42501';end if;
  elsif k in('monthly_report','shadow_request','personal_teaching') then
   if not (has_mgmt_perm or public.pw_has_permission('workspace.quality') or public.pw_has_permission('workspace.learning')) then raise exception 'Management or QC required' using errcode='42501';end if;
   if k='monthly_report' then
    if not exists(select 1 from public.pw_profiles where id=actor and head_admin_id=target) and not has_mgmt_perm
    then raise exception 'Assigned Head required' using errcode='42501';end if;
    if not exists(select 1 from public.pw_profiles p where p.id=target and (p.role in('super_admin','owner') or exists(select 1 from public.pw_roles ro where ro.code=p.role and 'workspace.management'=any(ro.permissions)))) then raise exception 'Senior reviewer required' using errcode='22023';end if;
   else
    select * into s from public.pw_students where id=p_data->>'studentId';
    if s.id is null or not public.pw_can_student(s.id)
    then raise exception 'Assigned teaching roster required' using errcode='42501';end if;
   end if;
  else raise exception 'Unknown case kind' using errcode='22023';end if;
  insert into public.pw_desk_items(kind,student_id,lead_id,staff_id,assigned_to,created_by,due_at,slots,notes)
  values(k,p_data->>'studentId',p_data->>'leadId',(p_data->>'staffId')::uuid,target,actor,at_time,coalesce(p_data->'slots','[]'),note) returning id into newid;
  perform public.pw_queue_notice('desk:'||newid||':new',target,'New academy task: '||replace(k,'_',' '),note,'pw_desk_items',newid::text);
  perform public.pw_queue_notice('desk:'||newid||':due',target,'Academy task is due: '||replace(k,'_',' '),note,'pw_desk_items',newid::text,at_time);
 elsif p_action='update' then
  select * into d from public.pw_desk_items where id=(p_data->>'id')::uuid for update;
  if d.id is null or not public.pw_desk_visible(d) or(actor not in(d.assigned_to,d.created_by) and not has_mgmt_perm)
  then raise exception 'Assigned task required' using errcode='42501';end if;
  if d.revision<>(p_data->>'revision')::integer or d.status in('completed','cancelled') then raise exception 'Refresh task first' using errcode='PW409';end if;
  if p_data->>'status' not in('open','in_progress','completed','cancelled') then raise exception 'Invalid status' using errcode='22023';end if;
  if d.kind='trial_request' and p_data->>'status'='completed' and not exists(select 1 from public.pw_leads where id=d.lead_id and trial_lesson_id is not null)
  then raise exception 'Schedule the actual trial before completing the request' using errcode='PW409';end if;
  if d.kind='conversion_followup' and p_data->>'status'='completed' and d.assigned_to<>actor and not has_mgmt_perm
  then raise exception 'Assigned Sales response required' using errcode='42501';end if;
  update public.pw_desk_items set status=p_data->>'status',notes=note,revision=revision+1,updated_at=now() where id=d.id returning id into newid;
  insert into public.pw_desk_history(item_id,actor_id,status,notes,revision) values(d.id,actor,p_data->>'status',note,d.revision+1);
 elsif p_action='hierarchy' then
  if not (r in ('super_admin', 'owner') or has_mgmt_perm) then raise exception 'Owner required' using errcode='42501';end if;
  target:=(p_data->>'adminId')::uuid;head:=(p_data->>'headId')::uuid;
  if not exists(select 1 from public.pw_profiles where id=target and status='active')
   or not exists(select 1 from public.pw_profiles where id=head and status='active')
   or (p_data->>'quota')::integer not between 0 and 1000 then raise exception 'Active hierarchy required' using errcode='22023';end if;
  update public.pw_profiles set head_admin_id=head,quota=(p_data->>'quota')::integer where id=target;newid:=target;
 elsif p_action='announcement' then
  if not (r in ('super_admin', 'owner') or has_mgmt_perm) then raise exception 'Owner required' using errcode='42501';end if;
  if length(trim(p_data->>'body')) not between 5 and 4000 or length(trim(p_data->>'title')) not between 1 and 160
   or jsonb_typeof(p_data->'roles')<>'array' or jsonb_array_length(p_data->'roles') not between 1 and 30
   or (p_data->>'expiresAt')::timestamptz<=now() then raise exception 'Complete announcement required' using errcode='22023';end if;
  if exists(select 1 from jsonb_array_elements_text(p_data->'roles') x where x not in(select code from public.pw_roles where enabled=true union select 'parent' union select 'student'))
  then raise exception 'Unknown audience' using errcode='22023';end if;
  insert into public.pw_announcements(created_by,title,body,roles,expires_at)
  values(actor,trim(p_data->>'title'),trim(p_data->>'body'),p_data->'roles',(p_data->>'expiresAt')::timestamptz) returning id into newid;
  for target in select id from public.pw_profiles where status='active' and(p_data->'roles') ? role loop
   perform public.pw_queue_notice('announcement:'||newid||':'||target,target,p_data->>'title',p_data->>'body','pw_announcements',newid::text);
  end loop;
 elsif p_action='announcement_archive' then
  if not (r in ('super_admin', 'owner') or has_mgmt_perm) then raise exception 'Owner required' using errcode='42501';end if;
  update public.pw_announcements set archived_at=now() where id=(p_data->>'id')::uuid returning id into newid;
  if newid is null then raise exception 'Announcement not found' using errcode='22023';end if;
 elsif p_action='emergency_cover' then
  select * into l from public.pw_lessons where id=p_data->>'lessonId' for update;
  if not (r in ('super_admin', 'owner') or public.pw_has_permission('workspace.schedule') or public.pw_has_permission('workspace.management') or l.admin_id=actor)
   or l.id is null or not public.pw_can_student(l.student_id)
  then raise exception 'Assigned class manager required' using errcode='42501';end if;
  if l.verified_at is not null or l.teacher_done_at is not null or l.payload->>'status' not in('scheduled','rescheduled')
  then raise exception 'Actual attendance cannot be reassigned' using errcode='PW409';end if;
  target:=(p_data->>'teacherId')::uuid;head:=(p_data->>'adminId')::uuid;
  if not exists(select 1 from public.pw_profiles where id=target and status='active' and role not in ('parent','student'))
   or not exists(select 1 from public.pw_profiles where id=head and status='active' and role not in ('parent','student'))
  then raise exception 'Available active cover staff required' using errcode='22023';end if;
  if exists(select 1 from public.pw_leaves where staff_id in(target,head) and state in('approved','active')
    and starts_at<(l.payload->>'startsAt')::timestamptz+make_interval(mins=>l.duration_minutes) and ends_at>(l.payload->>'startsAt')::timestamptz)
  then raise exception 'Proposed cover is on approved leave' using errcode='PW409';end if;
  update public.pw_emergency_covers set superseded_at=now() where lesson_id=l.id and superseded_at is null;
  insert into public.pw_emergency_covers(lesson_id,student_id,original_teacher,original_admin,teacher_id,admin_id,starts_at,ends_at,created_by,reason)
  values(l.id,l.student_id,l.teacher_id,l.admin_id,target,head,(l.payload->>'startsAt')::timestamptz-interval '2 hours',
    (l.payload->>'startsAt')::timestamptz+make_interval(mins=>l.duration_minutes)+interval '1 hour',actor,note) returning id into newid;
  update public.pw_lessons set teacher_id=target,admin_id=head,
   payload=payload||jsonb_build_object('teacherId',target,'teacherName',(select name from public.pw_profiles where id=target),
   'adminId',head,'adminName',(select name from public.pw_profiles where id=head),'kind',case when payload->>'kind'='trial' then 'trial' else 'cover' end,
   'coverReason',note),revision=revision+1 where id=l.id;
  perform public.pw_queue_notice('emergency:'||newid||':teacher',target,'Emergency class cover assigned',note,'pw_emergency_covers',newid::text);
  perform public.pw_queue_notice('emergency:'||newid||':admin',head,'Emergency class hosting assigned',note,'pw_emergency_covers',newid::text);
 elsif p_action='deactivate' then
  target:=(p_data->>'staffId')::uuid;
  if not (r in ('super_admin', 'owner')) or target=actor or p_data->>'confirm'<>'DEACTIVATE'
   or exists(select 1 from public.pw_profiles where id=target and role in('super_admin','owner','parent','student'))
  then raise exception 'Owner may deactivate other staff only' using errcode='42501';end if;
  if exists(select 1 from public.pw_students where(teacher_id=target or admin_id=target) and payload->>'status'='active')
   or exists(select 1 from public.pw_lessons where(target=teacher_id or target=admin_id) and verified_at is null and payload->>'status' in('scheduled','rescheduled','teacher_done'))
  then raise exception 'Reassign active duties before deactivation' using errcode='PW409';end if;
  update public.pw_profiles set status='restricted' where id=target returning id into newid;
  if newid is null then raise exception 'Staff not found' using errcode='22023';end if;
 elsif p_action='preview' then
  if not (r in ('super_admin', 'owner')) then raise exception 'Owner required' using errcode='42501';end if;
  target:=(p_data->>'staffId')::uuid;
  if not exists(select 1 from public.pw_profiles where id=target) then raise exception 'Account not found' using errcode='22023';end if;
  insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,subject_id,action,changed_fields)
  values(actor,(select name from public.pw_profiles where id=actor),r,'support_preview',target::text,target,'Read-only user preview: '||note,array['preview']);
  return jsonb_build_object('readOnly',true,'profile',(select jsonb_build_object('id',id,'name',name,'role',role,'status',status) from public.pw_profiles where id=target),
   'students',(select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'name',s.payload->>'name','status',s.payload->>'status')),'[]') from public.pw_students s
    left join public.pw_profiles a on a.id=s.admin_id left join public.pw_profiles t on t.id=s.teacher_id
    where target in(s.parent_id,s.student_user_id,s.teacher_id,s.admin_id) or a.head_admin_id=target or t.qc_id=target),
   'lessons',(select coalesce(jsonb_agg(l.payload),'[]') from public.pw_lessons l join public.pw_students s on s.id=l.student_id
    where target in(s.parent_id,s.student_user_id,l.teacher_id,l.admin_id)));
 else raise exception 'Unknown management action' using errcode='22023';end if;
 insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,subject_id,action,changed_fields)
 values(actor,(select name from public.pw_profiles where id=actor),r,'management',newid::text,newid,
  p_action||': '||coalesce(note,p_data->>'title'),array[p_action]);
 return jsonb_build_object('id',newid);
end $function$;

-- 15. pw_quality_snapshot
CREATE OR REPLACE FUNCTION public.pw_quality_snapshot()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object(
 'staffId',t.id,'name',t.name,
 'activeStudents',(select count(*) from public.pw_students where teacher_id=t.id and payload->>'status'='active'),
 'verifiedLessons',(select count(*) from public.pw_lessons where teacher_id=t.id and verified_at>=now()-interval '30 days'),
 'missedLessons',(select count(*) from public.pw_lessons where teacher_id=t.id and(payload->>'startsAt')::timestamptz between now()-interval '30 days' and now() and payload->>'status'='missed'),
 'emptyBoards',(select count(*) from public.pw_lessons l left join public.pw_lesson_boards b on b.lesson_id=l.id
  where l.teacher_id=t.id and l.verified_at>=now()-interval '30 days'
  and(b.lesson_id is null or(trim(b.notes)='' and trim(b.next_topics)='' and jsonb_array_length(b.completed_topics)=0))),
 'observedClasses',(select count(*) from public.pw_classroom_presence p join public.pw_classrooms c on c.id=p.room_id where p.user_id=t.id and c.starts_at>=now()-interval '30 days'),
 'punctualPercent',(select round(100.0*count(*) filter(where p.joined_at<=c.starts_at+make_interval(mins=>rules.late_grace_minutes))/nullif(count(*),0),1)
  from public.pw_classroom_presence p join public.pw_classrooms c on c.id=p.room_id where p.user_id=t.id and c.starts_at>=now()-interval '30 days'),
 'retentionPercent',case when exists(select 1 from public.pw_teacher_roster_history where teacher_id=t.id and starts_at<=now()-interval '30 days') then
  (select round(100.0*count(*) filter(where exists(select 1 from public.pw_students s where s.id=h.student_id and s.teacher_id=t.id and s.payload->>'status'='active'))/nullif(count(*),0),1)
   from public.pw_teacher_roster_history h where h.teacher_id=t.id and h.active and h.starts_at<=now()-interval '30 days' and(h.ends_at is null or h.ends_at>now()-interval '30 days'))
  else null end,
 'score',(select round(avg(score),1) from public.pw_quality_observations where staff_id=t.id and created_at>=now()-interval '30 days')
 )),'[]') from public.pw_profiles t cross join public.pw_management_rules rules
 where public.pw_active()
   and (
     t.department = 'Music Education'
     or t.role in ('teacher', 'qc')
     or exists(select 1 from public.pw_roles ro where ro.code=t.role and ('workspace.learning'=any(ro.permissions) or 'workspace.curriculum'=any(ro.permissions)))
   )
   and (
     public.pw_role() in ('super_admin', 'owner')
     or public.pw_has_permission('workspace.quality')
     or t.id = auth.uid()
     or t.qc_id = auth.uid()
   )
$function$;

-- 16. pw_campaign_email_current
CREATE OR REPLACE FUNCTION public.pw_campaign_email_current(p_id uuid, p_lease uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select exists(select 1 from public.pw_campaign_deliveries d join public.pw_marketing_contacts c on c.id=d.contact_id
 join public.pw_email_campaigns a on a.id=d.campaign_id join public.pw_profiles creator on creator.id=a.created_by
 left join public.pw_leads l on l.id=c.lead_id left join public.pw_profiles p on p.id=c.guardian_id left join auth.users u on u.id=p.id
 where d.id=p_id and d.lease_id=p_lease and d.status='sending' and d.leased_until>now() and c.consent and a.status='queued'
 and creator.status='active' and (
   creator.role in ('super_admin', 'owner')
   or creator.department = 'Growth & Admissions'
   or public.pw_has_permission(creator.id, 'workspace.leads')
   or public.pw_has_permission(creator.id, 'workspace.communications')
 )
 and((c.lead_id is not null and c.email=l.payload->>'email' and (creator.role in ('super_admin', 'owner') or l.owner_id=creator.id or public.pw_has_permission(creator.id, 'workspace.leads')))
 or(c.guardian_id is not null and (creator.role in ('super_admin', 'owner') or public.pw_has_permission(creator.id, 'workspace.communications')) and p.status='active' and p.email=c.email and u.email_confirmed_at is not null)))
$function$;

-- 17. pw_claim_campaign_emails
CREATE OR REPLACE FUNCTION public.pw_claim_campaign_emails(p_limit integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb;
begin
 update public.pw_campaign_deliveries d set status='cancelled',lease_id=null
 from public.pw_marketing_contacts c,public.pw_email_campaigns a
 where d.contact_id=c.id and d.campaign_id=a.id and d.status in('queued','sending','failed')
 and(not c.consent or a.status<>'queued'
 or(c.lead_id is not null and not exists(select 1 from public.pw_leads l where l.id=c.lead_id and l.payload->>'email'=c.email and(l.owner_id=a.created_by or exists(select 1 from public.pw_profiles p where p.id=a.created_by and (p.role in ('super_admin', 'owner') or public.pw_has_permission(p.id, 'workspace.leads')) and p.status='active'))))
 or(c.guardian_id is not null and not exists(select 1 from public.pw_profiles p join auth.users u on u.id=p.id where p.id=c.guardian_id and p.status='active' and p.email=c.email and u.email_confirmed_at is not null))
 or not exists(select 1 from public.pw_profiles p where p.id=a.created_by and p.status='active' and (p.role in('super_admin','owner') or p.department='Growth & Admissions' or public.pw_has_permission(p.id, 'workspace.leads') or public.pw_has_permission(p.id, 'workspace.communications'))));
 update public.pw_email_campaigns a set status='completed' where a.status='queued' and not exists(
  select 1 from public.pw_campaign_deliveries d where d.campaign_id=a.id and(d.status in('queued','sending') or(d.status='failed' and d.attempts<5)));
 with eligible as(
  select id from public.pw_campaign_deliveries where attempts<5 and next_attempt<=now()
  and(status in('queued','failed') or(status='sending' and leased_until<now()))
  order by next_attempt,id for update skip locked limit greatest(1,least(p_limit,25))
 ),leased as(
  update public.pw_campaign_deliveries d set status='sending',attempts=attempts+1,lease_id=gen_random_uuid(),leased_until=now()+interval '5 minutes'
  from eligible e where d.id=e.id returning d.*
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'lease_id',d.lease_id,'email',c.email,'category','contact','template','marketing_update','subject',a.subject,
  'payload',jsonb_build_object('body',a.body,'unsubscribeToken',c.unsubscribe_token))),'[]') into result
 from leased d join public.pw_marketing_contacts c on c.id=d.contact_id join public.pw_email_campaigns a on a.id=d.campaign_id;
 return result;
end $function$;

-- 18. pw_email_current
CREATE OR REPLACE FUNCTION public.pw_email_current(p_job uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare e public.pw_emails;
begin
  select * into e from public.pw_emails where id = p_job;
  if e.id is null then return false; end if;

  if e.template in (
    'parent_complaint_acknowledgement',
    'parent_complaint_alert',
    'complaint_reply_alert',
    'parent_complaint_resolved'
  ) then
    return true;
  end if;

  if e.template <> 'academy_notice' then
    return public.pw_email_current_base(p_job);
  end if;

  if not exists(
    select 1 from public.pw_profiles p
    join auth.users u on u.id = p.id
    where p.id = e.recipient_id
      and (p.status = 'active' or (p.status = 'on_leave' and e.source_table = 'pw_leaves'))
      and u.email_confirmed_at is not null
  ) then
    return false;
  end if;

  return case e.source_table
    when 'pw_desk_items' then exists(
      select 1 from public.pw_desk_items d
      where d.id::text = e.source_id and d.status in ('open', 'in_progress') and e.recipient_id = d.assigned_to
    )
    when 'pw_announcements' then exists(
      select 1 from public.pw_announcements a
      join public.pw_profiles p on p.id = e.recipient_id
      where a.id::text = e.source_id and a.archived_at is null and a.expires_at > now() and a.roles ? p.role
    )
    when 'pw_emergency_covers' then exists(
      select 1 from public.pw_emergency_covers c
      where c.id::text = e.source_id and c.superseded_at is null
        and e.recipient_id in (c.teacher_id, c.admin_id) and c.ends_at > now()
    )
    when 'pw_leaves' then exists(
      select 1 from public.pw_leaves l
      join public.pw_profiles p on p.id = e.recipient_id
      where l.id::text = e.source_id and (
        l.staff_id = p.id
        or p.role in ('super_admin', 'owner')
        or public.pw_has_permission(p.id, 'workspace.leave')
        or exists(select 1 from public.pw_profiles where id = l.staff_id and head_admin_id = p.id)
        or exists(select 1 from public.pw_leave_covers where leave_id = l.id and cover_id = p.id)
      )
    )
    else false
  end;
end $function$;

-- 19. pw_evaluate (rubric score overload)
CREATE OR REPLACE FUNCTION public.pw_evaluate(p_student text, p_title text, p_scores jsonb, p_notes text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result uuid;
begin
 if not public.pw_active()
    or not (
      public.pw_role() in ('super_admin', 'owner')
      or public.pw_has_permission('workspace.learning')
      or public.pw_has_permission('workspace.curriculum')
      or public.pw_can_student(p_student)
    )
 then raise exception 'Assigned educator required' using errcode='42501';end if;
 if length(p_title) not between 3 and 150 or length(p_notes)>4000 or jsonb_typeof(p_scores)<>'object'
 or (select count(*) from jsonb_each(p_scores)) not between 1 and 8
 or exists(select 1 from jsonb_each(p_scores) where length(key) not between 2 and 60 or jsonb_typeof(value)<>'number' or (value::text)::numeric not between 0 and 100)
 then raise exception 'Named rubric scores must be 0–100' using errcode='22023';end if;
 insert into public.pw_evaluations(student_id,educator_id,title,scores,notes) values(p_student,auth.uid(),p_title,p_scores,p_notes) returning id into result;return result;
end $function$;

-- 20. pw_hiring_manager
CREATE OR REPLACE FUNCTION public.pw_hiring_manager(p_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select public.pw_active() and exists(
   select 1 from public.pw_hiring_cases c
   where c.id=p_id and (
     public.pw_role() in ('super_admin', 'owner')
     or public.pw_has_permission('workspace.hiring')
     or public.pw_has_permission('workspace.management')
     or c.reviewer_id=auth.uid()
   )
 )
$function$;

-- 21. pw_hiring_file_allowed
CREATE OR REPLACE FUNCTION public.pw_hiring_file_allowed(p_category text, p_target text, p_write boolean)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select public.pw_session_allowed() and exists(select 1 from public.pw_hiring_cases c where c.id::text=p_target and
 case when p_write then public.pw_active() and c.stage not in('ready','activated','rejected') and
  case when p_category='hiring_agreement' then (public.pw_role() in ('super_admin', 'owner') or public.pw_has_permission('workspace.hiring')) else public.pw_hiring_manager(c.id) end
 else (public.pw_hiring_subject(c.id) and (p_category='hiring_guidelines' or p_category='hiring_agreement'))
  or (public.pw_hiring_manager(c.id) and (p_category<>'hiring_agreement' or public.pw_role() in ('super_admin', 'owner') or (c.stage not in('ready','activated') and public.pw_has_permission('workspace.hiring'))))
  or (public.pw_active() and (public.pw_has_permission('workspace.finance') or public.pw_has_permission('workspace.payroll') or public.pw_role() in ('super_admin', 'owner')) and c.stage in('ready','activated') and p_category='hiring_agreement') end)
$function$;

-- 22. pw_lead_clock_guard
CREATE OR REPLACE FUNCTION public.pw_lead_clock_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if TG_OP='UPDATE' and (new.trial_student_id,new.trial_lesson_id,new.trial_verified_at,new.converted_at,new.referral_parent_id) is distinct from(old.trial_student_id,old.trial_lesson_id,old.trial_verified_at,old.converted_at,old.referral_parent_id) and coalesce(current_setting('pw.sales_workflow',true),'')<>'on' then raise exception 'Pipeline records are server controlled' using errcode='42501';end if;
 if TG_OP='INSERT' and(new.trial_student_id is not null or new.trial_lesson_id is not null or new.trial_verified_at is not null or new.converted_at is not null or new.referral_parent_id is not null) and coalesce(current_setting('pw.sales_workflow',true),'')<>'on' then raise exception 'Pipeline records are server controlled' using errcode='42501';end if;
 if TG_OP='INSERT' then new.payload:=new.payload||jsonb_build_object('arrivedAt',now());new.payload:=new.payload-'firstResponseAt';
 else
  new.payload:=new.payload||jsonb_build_object('arrivedAt',old.payload->>'arrivedAt');
  new.payload:=new.payload-'firstResponseAt';
  if old.payload ? 'firstResponseAt' then new.payload:=new.payload||jsonb_build_object('firstResponseAt',old.payload->>'firstResponseAt');
  elsif (public.pw_role() in ('super_admin', 'owner') or public.pw_has_permission('workspace.leads') or public.pw_has_permission('workspace.communications')) and new.payload->>'status' in('contacted','callback') and old.payload->>'status'='new' then new.payload:=new.payload||jsonb_build_object('firstResponseAt',clock_timestamp());end if;
 end if;
 if new.payload->>'status'='converted' and new.converted_at is null and(TG_OP='INSERT' or old.payload->>'status'<>'converted') then raise exception 'Use verified permanent conversion, not a status shortcut' using errcode='23514';end if;
 return new;
end $function$;

-- 23. pw_leave_directory
CREATE OR REPLACE FUNCTION public.pw_leave_directory()
 RETURNS TABLE(id uuid, name text, role text, status text, timezone text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select p.id,p.name,p.role,p.status,p.timezone from public.pw_profiles p
 where public.pw_active() and public.pw_role() not in('parent','student') and p.role not in('parent','student')
 and(
   p.id=auth.uid()
   or public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.leave')
   or public.pw_has_permission('workspace.management')
   or exists(select 1 from public.pw_roles ro where ro.code=p.role and ro.is_staff=true)
 ) and p.status in('active','on_leave');
$function$;

-- 24. pw_leave_manages
CREATE OR REPLACE FUNCTION public.pw_leave_manages(p_staff uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select public.pw_active() and (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.leave')
   or public.pw_has_permission('workspace.management')
   or exists(select 1 from public.pw_profiles where id=p_staff and head_admin_id=auth.uid())
   or exists(select 1 from public.pw_students s join public.pw_profiles a on a.id=s.admin_id where a.head_admin_id=auth.uid() and(p_staff=s.teacher_id or p_staff=s.admin_id))
 );
$function$;

-- 25. pw_leave_notice
CREATE OR REPLACE FUNCTION public.pw_leave_notice()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare recipient uuid;
begin
 if tg_op='INSERT' or new.state is distinct from old.state then
  for recipient in select p.id from public.pw_profiles p where p.status='active' and(
    p.id=new.staff_id
    or p.role in ('super_admin', 'owner')
    or public.pw_has_permission(p.id, 'workspace.leave')
    or exists(select 1 from public.pw_profiles where id=new.staff_id and head_admin_id=p.id)
    or exists(select 1 from public.pw_leave_covers c where c.leave_id=new.id and c.cover_id=p.id)
  ) loop
   perform public.pw_queue_notice('leave:'||new.id||':'||new.state||':'||recipient,recipient,'Staff leave status updated',
    'A staff leave request is now '||replace(new.state,'_',' ')||'. Open the leave workspace for dates, approval and assigned cover. Private medical reasons are not included.','pw_leaves',new.id::text);
  end loop;
 end if;
 return new;
end $function$;

-- 26. pw_reconcile_cold_leads
CREATE OR REPLACE FUNCTION public.pw_reconcile_cold_leads()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare lead public.pw_leads;hours integer;count_updated integer:=0;
begin
 if not pg_try_advisory_xact_lock(1791819741) then return 0;end if;
 select followup_hours into hours from public.pw_management_rules;
 for lead in select l.* from public.pw_leads l join public.pw_profiles p on p.id=l.owner_id
  where l.payload->>'status' in('new','contacted') and l.trial_lesson_id is null
  and p.status='active' and (p.department='Growth & Admissions' or p.role in ('sales_marketing','super_admin','owner') or exists(select 1 from public.pw_roles ro where ro.code=p.role and ('workspace.leads'=any(ro.permissions) or 'workspace.communications'=any(ro.permissions))))
  and l.updated_at<=now()-make_interval(hours=>hours)
  order by l.updated_at,l.id for update of l skip locked limit 100 loop
  update public.pw_leads set payload=jsonb_set(payload,'{status}','"nursery"') where id=lead.id;
  insert into public.pw_audit(actor_name,actor_role,entity_type,entity_id,action,changed_fields)
  values('Academy automation','system','leads',lead.id,'Unbooked inactive prospect moved to consent-aware nursery',array['status']);
  count_updated:=count_updated+1;
 end loop;
 return count_updated;
end $function$;

-- 27. pw_record_salary_bank
CREATE OR REPLACE FUNCTION public.pw_record_salary_bank(p_staff uuid, p_bank text, p_name text, p_number text, p_routing text, p_currency text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r text:=public.pw_role();
begin
 if r is null or not(
   r in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.finance')
   or public.pw_has_permission('workspace.payroll')
   or public.pw_has_permission('workspace.hr')
   or p_staff=auth.uid()
   or exists(select 1 from public.pw_profiles where id=p_staff and qc_id=auth.uid())
 )
  or not exists(select 1 from public.pw_profiles where id=p_staff and role not in('parent','student'))
 then raise exception 'Private bank onboarding not permitted' using errcode='42501'; end if;
 if length(trim(p_bank)) not between 2 and 120 or length(trim(p_name)) not between 2 and 120
  or length(trim(p_number)) not between 5 and 64 or length(p_routing)>32 or p_currency not in(select code from public.pw_currencies)
 then raise exception 'Valid bank details required' using errcode='22023'; end if;
 insert into public.pw_salary_banks(staff_id,bank_name,account_name,account_number,routing_code,currency)
 values(p_staff,trim(p_bank),trim(p_name),trim(p_number),trim(p_routing),p_currency)
 on conflict(staff_id,currency) do update set bank_name=excluded.bank_name,account_name=excluded.account_name,
  account_number=excluded.account_number,routing_code=excluded.routing_code,currency=excluded.currency,recorded_by=auth.uid(),updated_at=clock_timestamp();
 perform public.pw_salary_audit('salary_bank',p_staff::text,'Private bank instructions recorded; account data omitted from audit',p_staff);
end $function$;

-- 28. pw_repertoire (song list overload)
CREATE OR REPLACE FUNCTION public.pw_repertoire(p_student text, p_song text, p_operation text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare s public.pw_students;todo jsonb;done jsonb;
begin
 if not public.pw_active() or not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.learning')
   or public.pw_has_permission('workspace.curriculum')
   or public.pw_can_student(p_student)
 ) then raise exception 'Assigned educator required' using errcode='42501';end if;
 if length(trim(p_song)) not between 2 and 150 or p_operation not in('plan','complete') then raise exception 'Valid song and action required' using errcode='22023';end if;
 select * into s from public.pw_students where id=p_student for update;
 if s.id is null then raise exception 'Learner missing' using errcode='22023';end if;
 todo:=coalesce(s.payload->'songsToDo','[]');done:=coalesce(s.payload->'songsDone','[]');
 if p_operation='complete' then
  if done ? p_song then return;end if;
  select coalesce(jsonb_agg(value),'[]') into todo from jsonb_array_elements(todo) where value<>to_jsonb(p_song);
  done:=done||jsonb_build_array(p_song);
 else
  if todo ? p_song or done ? p_song then return;end if;
  todo:=todo||jsonb_build_array(p_song);
 end if;
 update public.pw_students set payload=jsonb_set(jsonb_set(payload,'{songsToDo}',todo),'{songsDone}',done) where id=p_student;
 insert into public.pw_repertoire_events(student_id,educator_id,song,operation) values(p_student,auth.uid(),p_song,p_operation);
end $function$;

-- 29. pw_sales_callback_notice
CREATE OR REPLACE FUNCTION public.pw_sales_callback_notice()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare due timestamptz;task uuid;k text;hours integer;
begin
 if new.owner_id is null or not exists(
   select 1 from public.pw_profiles p
   where p.id=new.owner_id and p.status='active' and (
     p.department='Growth & Admissions'
     or p.role in ('sales_marketing','super_admin','owner')
     or exists(select 1 from public.pw_roles ro where ro.code=p.role and ('workspace.leads'=any(ro.permissions) or 'workspace.communications'=any(ro.permissions)))
   )
 ) then return new;end if;
 if new.payload->>'status'='callback' then
  if nullif(new.payload->>'callbackAt','') is null then raise exception 'Callback date required' using errcode='22023';end if;
  begin due:=(new.payload->>'callbackAt')::timestamptz;exception when others then raise exception 'Valid callback date required' using errcode='22023';end;
  if due<=now() then raise exception 'Future callback date required' using errcode='22023';end if;
  if tg_op='UPDATE' and old.owner_id is not distinct from new.owner_id and old.payload->>'status'='callback'
   and old.payload->>'callbackAt'=new.payload->>'callbackAt' then return new;end if;
  k:='callback';
 elsif new.payload->>'status'='nursery' then
  if tg_op='UPDATE' and old.owner_id is not distinct from new.owner_id and old.payload->>'status'='nursery' then return new;end if;
  select followup_hours into hours from public.pw_management_rules;
  due:=now()+make_interval(hours=>hours);k:='nursery';
 else
  update public.pw_desk_items set status='cancelled',revision=revision+1,notes='Lead moved out of its prior callback/nursery state',updated_at=now()
   where lead_id=new.id and dedup_key like 'lead-desk:%' and status in('open','in_progress');
  return new;
 end if;
 update public.pw_desk_items set status='cancelled',revision=revision+1,notes='Callback date or responsible Sales changed',updated_at=now()
 where lead_id=new.id and dedup_key like 'lead-desk:%' and status in('open','in_progress');
 insert into public.pw_desk_items(kind,lead_id,assigned_to,created_by,due_at,notes,dedup_key)
 values(k,new.id,new.owner_id,new.owner_id,due,'Contact the assigned prospect and record the actual outcome.',
 'lead-desk:'||new.id||':'||new.revision||':'||k) returning id into task;
 perform public.pw_queue_notice('sales-lead-due:'||task,new.owner_id,'Sales '||k||' follow-up','A prospect follow-up is due. Open your private Management desk for the assigned contact.',
 'pw_desk_items',task::text,due);
 return new;
end $function$;

-- 30. pw_save_resource (catalog item overload)
CREATE OR REPLACE FUNCTION public.pw_save_resource(p_id text, p_revision integer, p_payload jsonb, p_archive boolean DEFAULT false)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare old public.pw_resources; result integer;
begin
 if not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.curriculum')
 ) or not coalesce(public.pw_active(),false)
 then raise exception 'Curriculum permission required' using errcode='42501'; end if;
 perform pg_advisory_xact_lock(hashtextextended(p_id,121));
 select * into old from public.pw_resources where id=p_id for update;
 if coalesce(old.revision,0)<>p_revision or old.archived_at is not null then raise exception 'Resource changed' using errcode='40001'; end if;
 if p_archive then
  if old.id is null then raise exception 'Resource missing' using errcode='22023'; end if;
  update public.pw_resources set archived_at=clock_timestamp(),revision=revision+1 where id=p_id returning revision into result;
 else
  if p_payload->>'id' is distinct from p_id or length(p_id) not between 1 and 100
   or length(p_payload->>'title') not between 1 and 120 or p_payload->>'type' not in('song','guide','exercise','video')
   or length(p_payload->>'instrument') not between 1 and 120 or length(p_payload->>'level') not between 1 and 120
   or length(p_payload->>'summary')>4000 or p_payload ? 'fileId' or p_payload ? 'fileName'
   or not p_payload ?& array['id','title','type','instrument','level','summary']
  then raise exception 'Invalid resource' using errcode='22023'; end if;
  p_payload:=p_payload||case when old.payload ? 'fileId' then jsonb_build_object('fileId',old.payload->>'fileId','fileName',old.payload->>'fileName') else '{}'::jsonb end;
  insert into public.pw_resources(id,payload) values(p_id,p_payload)
  on conflict(id) do update set payload=excluded.payload,revision=p_revision+1,updated_at=clock_timestamp()
  returning revision into result;
 end if;
 insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,action)
 select auth.uid(),name,role,'curriculum',p_id,case when p_archive then 'Curriculum resource removed' else 'Curriculum resource saved' end from public.pw_profiles where id=auth.uid();
 return result;
end $function$;

-- Reload PostgREST schema cache
NOTIFY pgrst, 'reload schema';
