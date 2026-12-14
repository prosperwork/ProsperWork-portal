-- Migration 069: Universal Dynamic Permissions and Database Constraints
-- Replaces rigid role checks in database procedures with dynamic permissions
-- Relaxes check constraints to support custom staff roles and custom email categories

-- 1. Ensure pw_has_permission overloads exist
CREATE OR REPLACE FUNCTION public.pw_has_permission(p_perm text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(
    public.pw_active() and (
      public.pw_role() in ('super_admin', 'owner')
      or exists (
        select 1 from public.pw_roles r
        where r.code = public.pw_role()
          and r.enabled = true
          and p_perm = any(r.permissions)
      )
    ),
    false
  );
$function$;

CREATE OR REPLACE FUNCTION public.pw_has_permission(p_user_id uuid, p_perm text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(
    exists(
      select 1 from public.pw_profiles p
      join public.pw_roles r on r.code = p.role
      where p.id = p_user_id
        and p.status in ('active','on_leave')
        and r.enabled = true
        and (p.role in ('super_admin', 'owner') or p_perm = any(r.permissions))
    ),
    false
  );
$function$;

-- 2. Relax Database Constraints
ALTER TABLE public.pw_leave_covers DROP CONSTRAINT IF EXISTS pw_leave_covers_duty_check;
ALTER TABLE public.pw_leave_covers ADD CONSTRAINT pw_leave_covers_duty_check CHECK (length(duty) between 1 and 80);

ALTER TABLE public.pw_leaves DROP CONSTRAINT IF EXISTS pw_leaves_route_check;
ALTER TABLE public.pw_leaves ADD CONSTRAINT pw_leaves_route_check CHECK (length(route) between 1 and 80);

ALTER TABLE public.pw_emails DROP CONSTRAINT IF EXISTS pw_emails_category_check;
ALTER TABLE public.pw_emails ADD CONSTRAINT pw_emails_category_check CHECK (length(category) between 1 and 80);

-- 3. Dynamic Learning and Resource Management Procedures
CREATE OR REPLACE FUNCTION public.pw_save_resource(p_lesson text, p_title text, p_url text, p_bytes bigint, p_mime text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare res uuid;
begin
 if not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.curriculum')
   or public.pw_has_permission('workspace.learning')
 ) or not coalesce(public.pw_active(), false)
 then raise exception 'Permission required to manage resources' using errcode='42501'; end if;
 insert into public.pw_lesson_resources(lesson_id,title,storage_path,bytes,mime_type,uploaded_by)
   values(p_lesson,trim(p_title),p_url,p_bytes,p_mime,auth.uid()) returning id into res;
 insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,action,changed_fields)
   select auth.uid(),name,role,'lesson_resource',res::text,'Resource uploaded',array['title','storage_path']
   from public.pw_profiles where id=auth.uid();
 return res;
end $function$;

CREATE OR REPLACE FUNCTION public.pw_save_board(p_lesson text, p_elements jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare l public.pw_lessons; b public.pw_lesson_boards; r text:=public.pw_role();
begin
 select * into l from public.pw_lessons where id=p_lesson;
 if l.id is null or not public.pw_active()
    or not (
      l.teacher_id=auth.uid()
      or r in ('super_admin', 'owner')
      or public.pw_has_permission('workspace.curriculum')
      or public.pw_has_permission('workspace.learning')
      or public.pw_can_student(l.student_id)
    )
 then raise exception 'Permission required to save lesson board' using errcode='42501'; end if;
 if jsonb_array_length(p_elements)>200 then raise exception 'Element limit exceeded' using errcode='PW003'; end if;
 insert into public.pw_lesson_boards(lesson_id,elements,saved_by)
   values(p_lesson,p_elements,auth.uid())
   on conflict(lesson_id) do update set elements=excluded.elements, saved_by=excluded.saved_by, saved_at=now();
 insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,student_id,action)
   select auth.uid(),name,role,'lesson_board',p_lesson,l.teacher_id,'Lesson board saved' from public.pw_profiles where id=auth.uid();
end $function$;

CREATE OR REPLACE FUNCTION public.pw_evaluate(p_student text, p_dimensions jsonb, p_rubric text DEFAULT ''::text, p_evidence text DEFAULT ''::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare eid uuid;
begin
 if not public.pw_active()
    or not (
      public.pw_role() in ('super_admin', 'owner')
      or public.pw_has_permission('workspace.learning')
      or public.pw_has_permission('workspace.curriculum')
      or public.pw_has_permission('workspace.students')
      or public.pw_can_student(p_student)
    )
 then raise exception 'Permission required for student evaluations' using errcode='42501'; end if;
 insert into public.pw_student_evaluations(student_id,evaluator_id,dimensions,rubric_notes,evidence_url)
   values(p_student,auth.uid(),p_dimensions,trim(p_rubric),trim(p_evidence)) returning id into eid;
 return eid;
end $function$;

CREATE OR REPLACE FUNCTION public.pw_repertoire(p_student text, p_piece text, p_composer text, p_status text, p_target date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare rid uuid;
begin
 if not public.pw_active()
    or not (
      public.pw_role() in ('super_admin', 'owner')
      or public.pw_has_permission('workspace.learning')
      or public.pw_has_permission('workspace.curriculum')
      or public.pw_has_permission('workspace.students')
      or public.pw_can_student(p_student)
    )
 then raise exception 'Permission required for repertoire' using errcode='42501'; end if;
 insert into public.pw_repertoire(student_id,piece,composer,status,target_date)
   values(p_student,trim(p_piece),trim(p_composer),p_status,p_target) returning id into rid;
 return rid;
end $function$;

-- 4. Dynamic Billing & Financial Procedures
CREATE OR REPLACE FUNCTION public.pw_billing_directory()
 RETURNS TABLE(id text, parent_id uuid, name text, parent_name text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.finance')
   or public.pw_has_permission('workspace.documents')
   or public.pw_has_permission('workspace.operations')
 ) or not coalesce(public.pw_active(), false) then
   raise exception 'Billing department required' using errcode='42501';
 end if;
 return query select s.id,s.parent_id,s.payload->>'name',s.payload->>'parentName' from public.pw_students s order by s.payload->>'name';
end $function$;

CREATE OR REPLACE FUNCTION public.pw_financial_summary()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
declare
  result jsonb;
  converted jsonb;
  rules public.pw_finance_rules;
  profit_allowed boolean;
begin
  if not coalesce(
    public.pw_active() and (
      public.pw_role() in ('super_admin', 'owner', 'finance')
      or public.pw_has_permission('workspace.finance')
      or public.pw_has_permission('workspace.operations')
    ), false
  ) then
    return '[]'::jsonb;
  end if;

  select * into rules from public.pw_finance_rules;
  profit_allowed := public.pw_role() in ('super_admin', 'owner') or coalesce(rules.finance_profit, false);

  with entries as (
    select
      payload->>'currency' as currency,
      greatest(0, (payload->>'amount')::numeric - coalesce((payload->>'referralDiscount')::numeric, 0)) as amount,
      'income' as kind,
      (verified_at at time zone 'Africa/Lagos')::date as date
    from public.pw_payments
    where verified_at is not null and payload->>'status' = 'paid'
    union all
    select
      payload->>'currency',
      (payload->>'amount')::numeric,
      'expenses',
      (payload->>'date')::date
    from public.pw_expenses
    union all
    select
      currency,
      net,
      'payroll',
      (paid_at at time zone 'Africa/Lagos')::date
    from public.pw_salary_statements
    where paid_at is not null
  ),
  totals as (
    select
      currency,
      round(coalesce(sum(amount) filter (where kind = 'income'), 0), 2) as income,
      round(coalesce(sum(amount) filter (where kind = 'expenses'), 0), 2) as expenses,
      round(coalesce(sum(amount) filter (where kind = 'payroll'), 0), 2) as payroll
    from entries
    group by currency
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object('currency', currency, 'income', income, 'expenses', expenses, 'payroll', payroll) ||
      case
        when profit_allowed then jsonb_build_object(
          'estimatedTax', round(greatest(0, income - expenses - payroll) * coalesce(rules.tax_percent, 0) / 100, 2),
          'profit', round(income - expenses - payroll - round(greatest(0, income - expenses - payroll) * coalesce(rules.tax_percent, 0) / 100, 2), 2)
        )
        else '{}'::jsonb
      end
    ),
    '[]'
  ) into result
  from totals;

  with entries as (
    select
      payload->>'currency' as currency,
      greatest(0, (payload->>'amount')::numeric - coalesce((payload->>'referralDiscount')::numeric, 0)) as amount,
      'income' as kind,
      (verified_at at time zone 'Africa/Lagos')::date as date
    from public.pw_payments
    where verified_at is not null and payload->>'status' = 'paid'
    union all
    select
      payload->>'currency',
      (payload->>'amount')::numeric,
      'expenses',
      (payload->>'date')::date
    from public.pw_expenses
    union all
    select
      currency,
      net,
      'payroll',
      (paid_at at time zone 'Africa/Lagos')::date
    from public.pw_salary_statements
    where paid_at is not null
  ),
  converted_entries as (
    select
      e.*,
      case
        when currency = 'NGN' then 1
        else (select rate from public.pw_fx_rates where currency = e.currency and date <= e.date order by date desc limit 1)
      end as rate
    from entries e
  ),
  totals as (
    select
      count(*) filter (where rate is null) as missing,
      round(coalesce(sum(amount * rate) filter (where kind = 'income'), 0), 2) as income,
      round(coalesce(sum(amount * rate) filter (where kind = 'expenses'), 0), 2) as expenses,
      round(coalesce(sum(amount * rate) filter (where kind = 'payroll'), 0), 2) as payroll
    from converted_entries
  )
  select
    jsonb_build_object(
      'currency', 'NGN (dated conversion)',
      'missingRates', missing,
      'income', case when missing = 0 then income else null end,
      'expenses', case when missing = 0 then expenses else null end,
      'payroll', case when missing = 0 then payroll else null end
    ) ||
    case
      when profit_allowed then jsonb_build_object(
        'estimatedTax', case when missing = 0 then round(greatest(0, income - expenses - payroll) * coalesce(rules.tax_percent, 0) / 100, 2) else null end,
        'profit', case when missing = 0 then round(income - expenses - payroll - round(greatest(0, income - expenses - payroll) * coalesce(rules.tax_percent, 0) / 100, 2), 2) else null end
      )
      else '{}'::jsonb
    end
  into converted
  from totals;

  return coalesce(result, '[]'::jsonb) || jsonb_build_array(converted);
end $function$;

CREATE OR REPLACE FUNCTION public.pw_adjust_salary(p_statement uuid, p_kind text, p_amount numeric, p_reason text, p_remove uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare st public.pw_salary_statements; b public.pw_salary_batches; new_adjustments jsonb; item jsonb;
begin
 if not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.finance')
   or public.pw_has_permission('workspace.payroll')
 ) or not coalesce(public.pw_active(), false) then
   raise exception 'Finance adjustment access required' using errcode='42501';
 end if;
 select * into st from public.pw_salary_statements where id=p_statement;
 select * into b from public.pw_salary_batches where id=st.batch_id for update;
 if b.id is null or b.status<>'draft' then raise exception 'Only draft salaries can be adjusted' using errcode='40001'; end if;
 select * into st from public.pw_salary_statements where id=p_statement for update;
 if length(trim(p_reason))<5 or length(p_reason)>2000 then raise exception 'Written adjustment reason required' using errcode='22023'; end if;
 if p_remove is not null then
  select x into item from jsonb_array_elements(st.adjustments) x where x->>'id'=p_remove::text;
  if item is null then raise exception 'Adjustment not found' using errcode='40001'; end if;
  new_adjustments:=coalesce((select jsonb_agg(x) from jsonb_array_elements(st.adjustments) x where x->>'id'<>p_remove::text),'[]');
  p_amount:=-(item->>'amount')::numeric*case when item->>'kind'='bonus' then 1 else -1 end;
 else
  if p_kind not in('bonus','deduction','loan_deduction') or p_amount<=0 or p_amount>1000000000 or round(p_amount,2)<>p_amount
  then raise exception 'Valid bonus or deduction required' using errcode='22023'; end if;
  new_adjustments:=st.adjustments||jsonb_build_array(jsonb_build_object('id',gen_random_uuid(),'kind',p_kind,'amount',p_amount,'reason',trim(p_reason),'actorId',auth.uid(),'at',clock_timestamp()));
  p_amount:=p_amount*case when p_kind='bonus' then 1 else -1 end;
 end if;
 update public.pw_salary_statements set adjustments=new_adjustments,net=net+p_amount where id=st.id;
 update public.pw_salary_batches set revision=revision+1 where id=b.id;
 perform public.pw_salary_audit('salary_statement',st.id::text,case when p_remove is null then 'Salary adjustment: ' else 'Salary adjustment reversed: ' end||trim(p_reason),st.staff_id);
end $function$;

CREATE OR REPLACE FUNCTION public.pw_mark_salary_paid(p_statement uuid, p_reference text, p_confirmed boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare st public.pw_salary_statements; b public.pw_salary_batches;
begin
 if not (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.finance')
   or public.pw_has_permission('workspace.payroll')
 ) or not coalesce(public.pw_active(), false) then
   raise exception 'Disbursement recording not permitted' using errcode='42501';
 end if;
 select * into st from public.pw_salary_statements where id=p_statement;
 select * into b from public.pw_salary_batches where id=st.batch_id for update;
 select * into st from public.pw_salary_statements where id=p_statement for update;
 if b.status not in('approved','paid') or st.paid_at is not null or st.net<=0 then raise exception 'Approved positive unpaid salary required' using errcode='40001'; end if;
 if p_confirmed is distinct from true or length(trim(p_reference))<5 or length(p_reference)>160 then raise exception 'Confirm actual completed bank transfer and reference' using errcode='22023'; end if;
 if not exists(select 1 from public.pw_salary_banks where staff_id=st.staff_id and currency=st.currency) then raise exception 'Matching private bank instructions required' using errcode='PW107'; end if;
 update public.pw_salary_statements set paid_at=clock_timestamp(),paid_by=auth.uid(),transfer_reference=trim(p_reference) where id=st.id;
 if not exists(select 1 from public.pw_salary_statements where batch_id=b.id and net>0 and paid_at is null)
 then update public.pw_salary_batches set status='paid',revision=revision+1 where id=b.id; end if;
 perform public.pw_salary_audit('salary_statement',st.id::text,'Finance recorded an already completed bank transfer; no bank transfer initiated by application',st.staff_id);
end $function$;

-- 5. Dynamic Classroom & Desk Permissions
CREATE OR REPLACE FUNCTION public.pw_classroom_access(p_lesson text, p_join boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare l public.pw_lessons;s public.pw_students; rules jsonb; opens timestamptz; closes timestamptz; room_id uuid;role_name text; allowed boolean;
begin
 select * into l from public.pw_lessons where id=p_lesson for share;
 select * into s from public.pw_students where id=l.student_id;
 role_name:=public.pw_role();
 allowed:=coalesce(public.pw_active() and s.payload->>'status'='active' and (
   role_name in ('super_admin', 'owner')
   or l.teacher_id=auth.uid()
   or l.admin_id=auth.uid()
   or public.pw_can_student(s.id)
   or public.pw_has_permission('workspace.schedule')
   or (role_name='parent' and s.parent_id=auth.uid())
   or (role_name='student' and s.student_user_id=auth.uid())
 ),false);
 if l.id is null or not allowed then raise exception 'Classroom access denied' using errcode='42501';end if;
 select settings into rules from public.pw_settings where singleton;
 opens:=(l.payload->>'startsAt')::timestamptz-make_interval(hours=>(rules->>'joinBeforeHours')::integer);
 closes:=(l.payload->>'startsAt')::timestamptz+make_interval(hours=>(rules->>'joinAfterHours')::integer);
 if p_join then
   if l.payload->>'status' not in ('scheduled','teacher_done','completed') or clock_timestamp()<opens or clock_timestamp()>=closes
   then raise exception 'Classroom outside join window' using errcode='PW006';end if;
   perform pg_advisory_xact_lock(hashtextextended(auth.uid()::text,80));
   if (select count(*) from public.pw_audit where actor_id=auth.uid() and entity_type='pw_classrooms'
     and action='Classroom access authorized' and created_at>clock_timestamp()-interval '1 minute')>=10
   then raise exception 'Join request rate limit' using errcode='PW429';end if;
   insert into public.pw_classrooms(lesson_id,starts_at,closes_at)
     values(l.id,(l.payload->>'startsAt')::timestamptz,closes)
     on conflict(lesson_id,starts_at) do update set closes_at=excluded.closes_at,closed_at=null
     returning id into room_id;
   insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,student_id,action,changed_fields)
   values(auth.uid(),(select name from public.pw_profiles where id=auth.uid()),role_name,'pw_classrooms',room_id::text,s.id,'Classroom access authorized',array['access']);
 end if;
 return jsonb_build_object('lesson',jsonb_build_object('id',l.id,'title',l.payload->>'title','studentName',s.payload->>'name',
   'startsAt',l.payload->>'startsAt','studentTimezone',s.payload->>'timezone','kind',l.payload->>'kind','durationMinutes',l.duration_minutes),
   'opensAt',opens,'closesAt',closes,'serverTime',clock_timestamp(),
   'joinEligible',l.payload->>'status' in ('scheduled','teacher_done','completed'),
   'joinOpen',l.payload->>'status' in ('scheduled','teacher_done','completed') and clock_timestamp()>=opens and clock_timestamp()<closes,
   'roomName',case when room_id is not null then 'pw-'||room_id::text else null end,
   'host', (role_name in ('super_admin','owner','head_admin','admin') or public.pw_has_permission('classroom.grant_tools') or public.pw_has_permission('workspace.schedule') or l.admin_id = auth.uid()));
end $function$;

CREATE OR REPLACE FUNCTION public.pw_desk_visible(p_item pw_desk_items)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(public.pw_active() and (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.management')
   or p_item.created_by=auth.uid()
   or p_item.assigned_to=auth.uid()
   or exists(select 1 from public.pw_profiles where id in (p_item.assigned_to, p_item.staff_id) and head_admin_id=auth.uid())
   or exists(select 1 from public.pw_students s join public.pw_profiles a on a.id=s.admin_id where s.id=p_item.student_id and a.head_admin_id=auth.uid())
   or exists(select 1 from public.pw_profiles where id=p_item.staff_id and qc_id=auth.uid())
 ), false)
$function$;

-- 6. Dynamic Complaints Guards
CREATE OR REPLACE FUNCTION public.pw_guard_complaints()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_role text;
  v_profile public.pw_profiles;
  v_student_name text;
begin
  if auth.uid() is null then
    return new;
  end if;

  v_role := public.pw_role();
  if not public.pw_active() or not public.pw_portal_allowed() or v_role is null then
    raise exception 'Active portal session required.' using errcode = '42501';
  end if;

  select * into v_profile from public.pw_profiles where id = auth.uid();

  if tg_op = 'INSERT' then
    if v_role = 'parent' then
      if new.parent_id <> auth.uid() then
        raise exception 'Parents can only create complaints for their own account.' using errcode = '42501';
      end if;
      if new.student_id is not null and not public.pw_can_student(new.student_id) then
        raise exception 'Selected student is not linked to your account.' using errcode = '42501';
      end if;
      new.parent_name := coalesce(nullif(trim(v_profile.name), ''), 'Guardian');
      new.parent_email := coalesce(nullif(trim(v_profile.email), ''), new.parent_email);
      if new.student_id is not null then
        select coalesce(payload->>'name', payload->>'childName') into v_student_name
        from public.pw_students where id = new.student_id;
        new.student_name := coalesce(v_student_name, new.student_name);
      end if;
    elsif not (
      v_role in ('super_admin', 'owner')
      or public.pw_has_permission('complaints.create')
      or public.pw_has_permission('workspace.complaints')
    ) then
      raise exception 'Unauthorized complaint creation.' using errcode = '42501';
    end if;

    new.status := 'open';
    new.resolution_notes := null;
    new.resolved_by := null;
    new.resolved_by_name := null;
    new.resolved_at := null;
    return new;
  end if;

  if tg_op = 'UPDATE' then
    if not (
      v_role in ('super_admin', 'owner')
      or public.pw_has_permission('complaints.manage')
      or public.pw_has_permission('workspace.complaints')
      or public.pw_has_permission('workspace.management')
    ) then
      raise exception 'Administrative staff access required to update complaints.' using errcode = '42501';
    end if;

    if new.id <> old.id
      or new.ticket_number <> old.ticket_number
      or new.parent_id <> old.parent_id
      or new.parent_name <> old.parent_name
      or new.parent_email <> old.parent_email
      or new.student_id is distinct from old.student_id
      or new.student_name is distinct from old.student_name
      or new.category <> old.category
      or new.subject <> old.subject
      or new.body <> old.body
      or new.submitted_at <> old.submitted_at then
      raise exception 'Complaint core fields cannot be altered after filing.' using errcode = '42501';
    end if;

    if new.status not in ('open', 'in_progress', 'resolved') then
      raise exception 'Invalid complaint status.' using errcode = '22023';
    end if;

    if new.status = 'resolved' and old.status <> 'resolved' then
      new.resolved_by := auth.uid();
      new.resolved_by_name := coalesce(nullif(trim(v_profile.name), ''), 'Administrator');
      new.resolved_at := now();
    end if;

    return new;
  end if;

  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.pw_guard_complaint_messages()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_role text;
  v_profile public.pw_profiles;
  v_complaint public.pw_complaints;
begin
  if auth.uid() is null then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE' or tg_op = 'DELETE' then
    raise exception 'Complaint conversation messages are immutable.' using errcode = '42501';
  end if;

  v_role := public.pw_role();
  if not public.pw_active() or not public.pw_portal_allowed() or v_role is null then
    raise exception 'Active portal session required.' using errcode = '42501';
  end if;

  select * into v_profile from public.pw_profiles where id = auth.uid();
  select * into v_complaint from public.pw_complaints where id = new.complaint_id;
  if v_complaint.id is null then
    raise exception 'Complaint ticket not found.' using errcode = '23503';
  end if;

  if v_role = 'parent' then
    if v_complaint.parent_id <> auth.uid() then
      raise exception 'You can only reply to your own inquiries.' using errcode = '42501';
    end if;
    if v_complaint.status = 'resolved' then
      raise exception 'Resolved complaints cannot receive further replies.' using errcode = '42501';
    end if;
  elsif not (
    v_role in ('super_admin', 'owner')
    or public.pw_has_permission('complaints.manage')
    or public.pw_has_permission('workspace.complaints')
    or public.pw_has_permission('workspace.management')
  ) then
    raise exception 'Unauthorized complaint reply.' using errcode = '42501';
  end if;

  new.sender_id := auth.uid();
  new.sender_role := v_role;
  new.sender_name := coalesce(nullif(trim(v_profile.name), ''), case when v_role = 'parent' then 'Parent' else 'Academy Administration' end);
  return new;
end $function$;

-- 7. Dynamic Reschedule Procedures
CREATE OR REPLACE FUNCTION public.pw_counter_reschedule(p_id uuid, p_slots jsonb, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.pw_reschedules;l public.pw_lessons;v jsonb;
begin
 select * into r from public.pw_reschedules where id=p_id for update;
 select * into l from public.pw_lessons where id=r.lesson_id;
 if not public.pw_active()
    or (l.teacher_id<>auth.uid() and not public.pw_has_permission('workspace.schedule') and public.pw_role() not in ('super_admin', 'owner'))
    or r.status<>'pending' or r.teacher_approved
 then raise exception 'Assigned teacher and pending request required' using errcode='42501';end if;
 if length(trim(p_reason)) not between 5 and 4000 or jsonb_typeof(p_slots)<>'array' or jsonb_array_length(p_slots) not between 1 and 10
 then raise exception 'Reason and alternative times required' using errcode='22023';end if;
 for v in select value from jsonb_array_elements(p_slots) loop
  if(v#>>'{}')::timestamptz<=now() then raise exception 'Future alternative required' using errcode='22023';end if;
 end loop;
 insert into public.pw_reschedule_counters(request_id,teacher_id,slots,reason) values(r.id,auth.uid(),p_slots,trim(p_reason));
 update public.pw_reschedules set counter_slots=p_slots,counter_reason=trim(p_reason),counter_selected=null,counter_accepted_at=null where id=r.id;
 insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,student_id,action,changed_fields)
 values(auth.uid(),(select name from public.pw_profiles where id=auth.uid()),public.pw_role(),'pw_reschedules',r.id::text,r.student_id,'Teacher offered alternatives: '||trim(p_reason),array['counter_slots','counter_reason']);
end $function$;

CREATE OR REPLACE FUNCTION public.pw_decide_reschedule_base(p_id uuid, p_decision text, p_slot timestamp with time zone DEFAULT NULL::timestamp with time zone, p_note text DEFAULT ''::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.pw_reschedules;l public.pw_lessons;is_teacher boolean;is_admin boolean;
begin
  select * into r from public.pw_reschedules where id=p_id for update;
  select * into l from public.pw_lessons where id=r.lesson_id for update;
  is_teacher:=coalesce(l.teacher_id=auth.uid(),false);
  is_admin:=coalesce(public.pw_manage_student(l.student_id) or public.pw_has_permission('workspace.schedule') or public.pw_role() in ('super_admin', 'owner'),false);
  if r.id is null or not coalesce(public.pw_active(),false) or not (is_teacher or is_admin) then
    raise exception 'Assigned approver required' using errcode='42501';
  end if;
  if r.status<>'pending' or (l.payload->>'startsAt')::timestamptz<>r.original_start or r.original_start<=now() then
    raise exception 'Request no longer current' using errcode='40001';
  end if;
  if length(p_note)>4000 then raise exception 'Note too long' using errcode='22023';end if;
  if p_decision='reject' then
    if length(trim(p_note))=0 then raise exception 'Rejection reason required' using errcode='22023';end if;
    update public.pw_reschedules set status='rejected',decision_note=trim(p_note) where id=r.id;
  elsif p_decision='approve' then
    if p_slot is null or p_slot<=now() or not exists(select 1 from jsonb_array_elements_text(r.slots) s where s::timestamptz=p_slot) then
      raise exception 'Choose an offered future slot' using errcode='22023';
    end if;
    if is_teacher then
      if r.teacher_approved and r.selected_slot<>p_slot then raise exception 'Confirmed slot is locked' using errcode='40001';end if;
      update public.pw_reschedules set teacher_approved=true,selected_slot=p_slot,teacher_approved_by=auth.uid(),teacher_approved_at=now(),decision_note=p_note where id=r.id;
    else
      if not r.teacher_approved then raise exception 'Teacher confirmation required first' using errcode='PW002';end if;
      if r.selected_slot<>p_slot then raise exception 'Approve the teacher confirmed slot' using errcode='22023';end if;
      update public.pw_reschedules set status='approved',admin_approved=true,admin_approved_by=auth.uid(),admin_approved_at=now(),decision_note=p_note where id=r.id;
      -- Normal lesson guards and audit remain enabled: an authorized administrator performs the move.
      update public.pw_lessons set payload=(payload-'requestedSlots')||jsonb_build_object('startsAt',p_slot,'status','scheduled') where id=l.id;
    end if;
  else raise exception 'Invalid decision' using errcode='22023';end if;
  insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,student_id,action,changed_fields)
  values(auth.uid(),(select name from public.pw_profiles where id=auth.uid()),public.pw_role(),'pw_reschedules',r.id::text,r.student_id,
    case when p_decision='reject' then 'Reschedule rejected' when is_teacher then 'Teacher confirmed reschedule' else 'Admin approved reschedule' end,array['status','selected_slot','decision_note']);
end $function$;

-- 8. Dynamic Operations Action
CREATE OR REPLACE FUNCTION public.pw_operations_action(p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r text:=public.pw_role();s public.pw_students;staff public.pw_profiles;x record;uid uuid;cid uuid;pid text;dd date;at_time timestamptz;notes text:=btrim(coalesce(p_data->>'notes',''));d integer;i integer;
begin
 if not coalesce(public.pw_active(),false) then raise exception 'Active staff required' using errcode='42501';end if;
 if p_action not in('generate','finance_settings') and length(notes)<5 then raise exception 'Written reason required' using errcode='22023';end if;
 if p_action in('contract','generate','contract_stop','expense','fx') then
  if not (r in ('super_admin', 'owner') or public.pw_has_permission('workspace.finance') or public.pw_has_permission('workspace.operations')) then
    raise exception 'Finance or Owner permission required' using errcode='42501';
  end if;
 elsif p_action='finance_settings' then
  if r not in ('super_admin', 'owner') then raise exception 'Owner required' using errcode='42501';end if;
 elsif p_action in('availability','availability_remove') then
  if not (r in ('super_admin', 'owner') or public.pw_has_permission('workspace.schedule') or public.pw_has_permission('workspace.operations') or exists (select 1 from public.pw_roles where code = r and is_staff = true)) then
    raise exception 'Scheduling staff required' using errcode='42501';
  end if;
 elsif p_action in('recurrence','pause','resume','reassign') then
  if not (r in ('super_admin', 'owner') or public.pw_has_permission('workspace.operations') or public.pw_has_permission('workspace.schedule') or public.pw_has_permission('workspace.management')) then
    raise exception 'Scheduling administrator required' using errcode='42501';
  end if;
 else raise exception 'Unknown operations action' using errcode='22023';
 end if;
 if p_action in('contract','recurrence','pause','reassign') then
  select * into s from public.pw_students where id=p_data->>'studentId' for update;
  if s.id is null or(p_action<>'contract' and not coalesce(public.pw_can_student(s.id),false)) then raise exception 'Child is not in your portfolio' using errcode='42501';end if;
 end if;
 if p_action='contract' then
  if s.parent_id is null then raise exception 'Linked parent required' using errcode='23514';end if;
  insert into public.pw_billing_contracts(student_id,amount,currency,terms,anchor,created_by) values(s.id,(p_data->>'amount')::numeric,p_data->>'currency',p_data->>'terms',(p_data->>'anchor')::date,auth.uid()) returning id into cid;
  perform public.pw_emit_contract_invoices(cid);
 elsif p_action='generate' then
  cid:=(p_data->>'id')::uuid;
   if exists(select 1 from public.pw_billing_contracts where id=cid and billing_hold and active) then raise exception 'Paused billing requires Finance review: stop held contract and agree a new restart anchor before generation' using errcode='23514';end if;
   perform public.pw_emit_contract_invoices(cid);
 elsif p_action='contract_stop' then
  update public.pw_billing_contracts set active=false where id=(p_data->>'id')::uuid and active;
 elsif p_action='fx' then
  insert into public.pw_fx_rates(currency,date,rate,notes,approved_by) values(p_data->>'currency',(p_data->>'date')::date,(p_data->>'rate')::numeric,notes,auth.uid()) returning id into cid;
 elsif p_action='finance_settings' then
  update public.pw_finance_rules set tax_percent=(p_data->>'taxPercent')::numeric,finance_profit=(p_data->>'financeProfit')::boolean,referral_percent=coalesce((p_data->>'referralPercent')::numeric,0);
 elsif p_action='expense' then
  pid:='expense_'||gen_random_uuid()::text;
  insert into public.pw_expenses(id,payload) values(pid,(p_data-'action'-'notes')||jsonb_build_object('id',pid));
 elsif p_action='availability' then
  uid:=(p_data->>'staffId')::uuid;
  select * into staff from public.pw_profiles where id=uid and status in('active','on_leave') and (role in('teacher','qc','admin','head_admin') or exists(select 1 from public.pw_roles where code=role and is_staff=true));
  if staff.id is null or(r not in ('super_admin', 'owner') and uid<>auth.uid()) then raise exception 'Only your own availability may be changed' using errcode='42501';end if;
  insert into public.pw_availability(staff_id,weekday,from_time,to_time) values(uid,(p_data->>'weekday')::integer,(p_data->>'from')::time,(p_data->>'to')::time) returning id into cid;
 elsif p_action='availability_remove' then
  delete from public.pw_availability where id=(p_data->>'id')::uuid and(r in ('super_admin', 'owner') or staff_id=auth.uid());
 elsif p_action='recurrence' then
  if(p_data->>'weekday')::integer not between 0 and 6 or(p_data->>'duration')::integer not between 1 and 180 then raise exception 'Invalid recurrence limits' using errcode='22023';end if;
  if s.payload->>'status'<>'active' or s.teacher_id is null or s.admin_id is null then raise exception 'Active child and assigned teacher/admin required' using errcode='23514';end if;
  if(p_data->>'startsOn')::date<current_date or(p_data->>'weeks')::integer not between 1 and 26 or not exists(select 1 from pg_timezone_names where name=p_data->>'zone') then raise exception 'Invalid recurrence dates or timezone' using errcode='22023';end if;
  if not exists(select 1 from public.pw_profiles where id=s.teacher_id and status='active') or not exists(select 1 from public.pw_profiles where id=s.admin_id and status='active') then raise exception 'Assigned staff must be active' using errcode='23514';end if;
  insert into public.pw_recurring_series(student_id,weekday,local_time,zone,minutes,starts_on,weeks,created_by) values(s.id,(p_data->>'weekday')::integer,(p_data->>'time')::time,p_data->>'zone',(p_data->>'duration')::integer,(p_data->>'startsOn')::date,(p_data->>'weeks')::integer,auth.uid()) returning id into cid;
  dd:=(p_data->>'startsOn')::date;d:=((p_data->>'weekday')::integer-extract(dow from dd)::integer+7)%7;dd:=dd+d;
  for i in 0..(p_data->>'weeks')::integer-1 loop
   at_time:=((dd+i*7)+(p_data->>'time')::time) at time zone(p_data->>'zone');
   pid:='series_'||replace(cid::text,'-','')||'_'||i;
   insert into public.pw_lessons(id,student_id,teacher_id,admin_id,payload) values(pid,s.id,s.teacher_id,s.admin_id,
    jsonb_build_object('id',pid,'studentId',s.id,'studentName',s.payload->>'name','teacherName',(select name from public.pw_profiles where id=s.teacher_id),'adminName',(select name from public.pw_profiles where id=s.admin_id),'title',s.payload->>'instrument'||' lesson','instrument',s.payload->>'instrument','startsAt',at_time,'studentTimezone',s.payload->>'timezone','status','scheduled','kind','standard','notes','','nextTopics','','durationMinutes',(p_data->>'duration')::integer,'durationReason',notes));
  end loop;
 elsif p_action='pause' then
  if s.payload->>'status'<>'active' or(p_data->>'resumeOn')::date<=current_date then raise exception 'Active child and future resume date required' using errcode='23514';end if;
  insert into public.pw_student_pauses(student_id,resume_on,reason,created_by) values(s.id,(p_data->>'resumeOn')::date,notes,auth.uid()) returning id into cid;
  for x in select * from public.pw_lessons where student_id=s.id and verified_at is null and payload->>'status' in('scheduled','rescheduled') and(payload->>'startsAt')::timestamptz>now() loop
   insert into public.pw_paused_lessons values(cid,x.id,x.payload);
   update public.pw_lessons set payload=payload||jsonb_build_object('status','cancelled','notes',coalesce(payload->>'notes','')||E'\nPaused: '||notes) where id=x.id;
  end loop;
  update public.pw_students set payload=jsonb_set(payload,'{status}','"paused"') where id=s.id;
 update public.pw_billing_contracts set billing_hold=true where student_id=s.id and active;
  elsif p_action='resume' then
  select * into s from public.pw_students where id=(select student_id from public.pw_student_pauses where id=(p_data->>'id')::uuid);
  if not coalesce(public.pw_can_student(s.id),false) then raise exception 'Pause is outside your portfolio' using errcode='42501';end if;
  perform public.pw_resume_pause((p_data->>'id')::uuid);
 elsif p_action='reassign' then
  if not (r in ('super_admin', 'owner', 'head_admin') or public.pw_has_permission('workspace.management') or public.pw_has_permission('workspace.operations')) then
    raise exception 'Management assigns permanent staff' using errcode='42501';
  end if;
  if not exists(
    select 1 from public.pw_profiles p
    join public.pw_roles ro on ro.code = p.role
    where p.id=(p_data->>'teacherId')::uuid and p.status='active'
      and (ro.department='Music Education' or p.role in ('teacher','qc') or 'workspace.learning'=any(ro.permissions))
  ) or not exists(
    select 1 from public.pw_profiles p
    join public.pw_roles ro on ro.code = p.role
    where p.id=(p_data->>'adminId')::uuid and p.status='active'
      and (ro.department<>'Music Education' or p.role in ('admin','head_admin') or 'workspace.management'=any(ro.permissions))
  ) then raise exception 'Compatible active staff required' using errcode='23514';end if;
  update public.pw_students set teacher_id=(p_data->>'teacherId')::uuid,admin_id=(p_data->>'adminId')::uuid,payload=payload||jsonb_build_object('teacherName',(select name from public.pw_profiles where id=(p_data->>'teacherId')::uuid),'adminName',(select name from public.pw_profiles where id=(p_data->>'adminId')::uuid)) where id=s.id;
  update public.pw_lessons set teacher_id=(p_data->>'teacherId')::uuid,admin_id=(p_data->>'adminId')::uuid,payload=payload||jsonb_build_object('teacherName',(select name from public.pw_profiles where id=(p_data->>'teacherId')::uuid),'adminName',(select name from public.pw_profiles where id=(p_data->>'adminId')::uuid)) where student_id=s.id and verified_at is null and payload->>'status' in('scheduled','rescheduled') and(payload->>'startsAt')::timestamptz>now();
 end if;
 insert into public.pw_operations_events(action,subject,actor,notes) values(p_action,coalesce(cid::text,pid,p_data->>'studentId',p_data->>'id',p_data->>'staffId'),auth.uid(),coalesce(nullif(notes,''),'Staff updated operational record'));
 return jsonb_build_object('ok',true,'id',cid);
end $function$;

-- 9. Dynamic Hiring Directory & Handoffs
CREATE OR REPLACE FUNCTION public.pw_hiring_directory()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'role',role,'status',status,'timezone',timezone,'email',case when public.pw_role() in ('super_admin', 'owner') then email else null end) order by name),'[]')
from public.pw_profiles where public.pw_active() and (
  public.pw_role() in ('super_admin', 'owner')
  or public.pw_has_permission('workspace.hiring')
  or public.pw_has_permission('workspace.management')
  or public.pw_has_permission('workspace.people')
)
and role not in('parent','student') and(status='active' or(public.pw_role() in ('super_admin', 'owner') and status='applicant'));
$function$;

CREATE OR REPLACE FUNCTION public.pw_hiring_handoffs()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'staff_id',c.staff_id,'name',c.name,'role',c.desired_role,'stage',c.stage,'start_date',c.start_date,'timezone',s.timezone,'finalized_at',c.finalized_at)),'[]')
 from public.pw_hiring_cases c join public.pw_profiles s on s.id=c.staff_id where c.stage in('ready','activated')
 and public.pw_active() and (
   public.pw_role() in ('super_admin', 'owner')
   or public.pw_has_permission('workspace.hiring')
   or public.pw_has_permission('workspace.finance')
   or public.pw_has_permission('workspace.management')
 );
$function$;

NOTIFY pgrst, 'reload schema';
