-- Migration 070: Dynamic Communications, Leave Planning, Quality Operations and Salary Transitions
-- Extends dynamic permission architecture to marketing communications, leave approvals, media reviews, quality sales, and salary transitions.

-- 1. Dynamic Communications Snapshot
CREATE OR REPLACE FUNCTION public.pw_communications_snapshot()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r text := public.pw_role();
  is_owner boolean := (r in ('super_admin', 'owner'));
  has_comms boolean := (is_owner or public.pw_has_permission('workspace.communications'));
begin
 if not coalesce(public.pw_active(), false) then raise exception 'Active account required' using errcode='42501'; end if;
 return jsonb_build_object(
 'contacts', (
   select coalesce(jsonb_agg(jsonb_build_object(
     'id', c.id,
     'leadId', c.lead_id,
     'guardianId', c.guardian_id,
     'email', c.email,
     'consent', c.consent,
     'eligible', case when c.guardian_id is not null then exists(
       select 1 from public.pw_profiles p join auth.users u on u.id=p.id where p.id=c.guardian_id and p.status='active' and p.email=c.email and u.email_confirmed_at is not null)
       else c.email=l.payload->>'email' end,
     'evidence', c.evidence,
     'changedAt', c.changed_at
   )), '[]')
   from public.pw_marketing_contacts c
   left join public.pw_leads l on l.id=c.lead_id
   where has_comms or c.guardian_id=auth.uid() or l.owner_id=auth.uid()
 ),
 'leads', (
   select coalesce(jsonb_agg(jsonb_build_object(
     'id', id,
     'name', payload->>'parentName',
     'email', payload->>'email'
   )), '[]')
   from public.pw_leads
   where has_comms or owner_id=auth.uid()
 ),
 'campaigns', (
   select coalesce(jsonb_agg(jsonb_build_object(
     'id', a.id,
     'subject', a.subject,
     'body', a.body,
     'status', a.status,
     'createdAt', a.created_at,
     'queued', (select count(*) from public.pw_campaign_deliveries where campaign_id=a.id and status in('queued','sending')),
     'sent', (select count(*) from public.pw_campaign_deliveries where campaign_id=a.id and status='sent'),
     'failed', (select count(*) from public.pw_campaign_deliveries where campaign_id=a.id and status='failed'),
     'cancelled', (select count(*) from public.pw_campaign_deliveries where campaign_id=a.id and status='cancelled')
   )), '[]')
   from public.pw_email_campaigns a
   where has_comms or a.created_by=auth.uid()
 )
 );
end $function$;

-- 2. Dynamic Communications Action
CREATE OR REPLACE FUNCTION public.pw_communications_action(p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid := auth.uid();
  r text := public.pw_role();
  is_owner boolean := (r in ('super_admin', 'owner'));
  has_comms boolean := (is_owner or public.pw_has_permission('workspace.communications'));
  has_leads boolean := (has_comms or public.pw_has_permission('workspace.leads'));
  lid text := p_data->>'leadId';
  address text;
  cid uuid;
  n integer;
  why text := trim(p_data->>'reason');
begin
 if not coalesce(public.pw_active(), false) then raise exception 'Active account required' using errcode='42501'; end if;
 if why is null or length(why) not between 5 and 2000 then raise exception 'Evidence required' using errcode='22023'; end if;
 if p_action='consent' then
  if lid is null then
   if r<>'parent' then raise exception 'Guardian preference only' using errcode='42501'; end if;
   select email into address from public.pw_profiles where id=actor;
   insert into public.pw_marketing_contacts(guardian_id,email,consent,evidence,recorded_by)
   values(actor,address,(p_data->>'enabled')::boolean,why,actor)
   on conflict(guardian_id) do update set email=excluded.email,consent=excluded.consent,evidence=excluded.evidence,recorded_by=actor,changed_at=now()
   returning id into cid;
  else
   if not (has_comms or has_leads or exists(select 1 from public.pw_leads where id=lid and owner_id=actor))
    then raise exception 'Assigned Sales consent evidence only' using errcode='42501'; end if;
   select payload->>'email' into address from public.pw_leads where id=lid;
   if address is null or address!~'^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then raise exception 'Valid contact email required' using errcode='22023'; end if;
   insert into public.pw_marketing_contacts(lead_id,email,consent,evidence,recorded_by)
   values(lid,address,(p_data->>'enabled')::boolean,why,actor)
   on conflict(lead_id) do update set email=excluded.email,consent=excluded.consent,evidence=excluded.evidence,recorded_by=actor,changed_at=now()
   returning id into cid;
  end if;
  if not(p_data->>'enabled')::boolean then update public.pw_campaign_deliveries set status='cancelled',lease_id=null where contact_id=cid and status in('queued','failed','sending'); end if;
 elsif p_action='campaign' then
  if not has_comms then raise exception 'Sales or owner required' using errcode='42501'; end if;
  if p_data->>'confirm' is distinct from 'SEND' or length(trim(p_data->>'subject')) not between 1 and 160
   or length(trim(p_data->>'body')) not between 5 and 5000 or p_data->>'audience' not in('families','leads','all')
   or (not is_owner and p_data->>'audience'<>'leads') then raise exception 'Complete authorized campaign required' using errcode='22023'; end if;
  if p_data->>'requestId' is null then raise exception 'Request identity required' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended(actor::text||((p_data->>'requestId')::uuid)::text,0));
  select id into cid from public.pw_email_campaigns where created_by=actor and request_key=(p_data->>'requestId')::uuid;
  if cid is not null then
   if not exists(select 1 from public.pw_email_campaigns where id=cid and subject=trim(p_data->>'subject') and body=trim(p_data->>'body') and audience=p_data->>'audience')
   then raise exception 'Request identity already used for different content' using errcode='PW409'; end if;
   return jsonb_build_object('id',cid,'recipients',(select count(*) from public.pw_campaign_deliveries where campaign_id=cid));
  end if;
  insert into public.pw_email_campaigns(created_by,request_key,subject,body,audience,reason)
   values(actor,(p_data->>'requestId')::uuid,trim(p_data->>'subject'),trim(p_data->>'body'),p_data->>'audience',why) returning id into cid;
  insert into public.pw_campaign_deliveries(campaign_id,contact_id)
  select cid,c.id from public.pw_marketing_contacts c
  left join public.pw_leads l on l.id=c.lead_id
  left join public.pw_profiles p on p.id=c.guardian_id
  left join auth.users u on u.id=p.id
  where c.consent and(
   (c.lead_id is not null and p_data->>'audience' in('leads','all') and (has_comms or l.owner_id=actor) and c.email=l.payload->>'email')
   or (c.guardian_id is not null and is_owner and p_data->>'audience' in('families','all') and p.status='active' and u.email_confirmed_at is not null and c.email=p.email)
  ) order by c.id;
  get diagnostics n=row_count;
  if n=0 then raise exception 'No eligible consented recipients' using errcode='22023'; end if;
 elsif p_action='cancel' then
  select id into cid from public.pw_email_campaigns where id=(p_data->>'id')::uuid and status='queued' and(is_owner or created_by=actor) for update;
  if cid is null or not has_comms then raise exception 'Open own campaign required' using errcode='42501'; end if;
  update public.pw_email_campaigns set status='cancelled' where id=cid;
  update public.pw_campaign_deliveries set status='cancelled',lease_id=null where campaign_id=cid and status in('queued','sending','failed');
 else raise exception 'Unknown action' using errcode='22023'; end if;
 insert into public.pw_audit(actor_id,actor_name,actor_role,entity_type,entity_id,action,changed_fields)
 values(actor,(select name from public.pw_profiles where id=actor),r,'communications',cid::text,p_action||': '||why,array[p_action]);
 return jsonb_build_object('id',cid,'recipients',n);
end $function$;

-- 3. Dynamic Quality & Sales Action
CREATE OR REPLACE FUNCTION public.pw_quality_sales_action(p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r text := public.pw_role();
  is_owner boolean := (r in ('super_admin', 'owner'));
  l public.pw_leads;
  s public.pw_students;
  t public.pw_profiles;
  uid uuid;
  pid text;
  notes text := btrim(coalesce(p_data->>'notes',''));
begin
 if not coalesce(public.pw_active(),false) then raise exception 'Active staff required' using errcode='42501';end if;
 if p_action not in('trial','convert') and length(notes)<5 then raise exception 'Written reason required' using errcode='22023';end if;
 if p_action='referral' then
  if r<>'parent' then raise exception 'Guardian referral only' using errcode='42501';end if;
  pid:='lead_'||gen_random_uuid()::text;
  select * into t from public.pw_profiles where role='sales_marketing' and status='active' order by random() limit 1;
  insert into public.pw_leads(id,owner_id,payload) values(pid,t.id,jsonb_build_object('id',pid,'parentName',p_data->>'parentName','email',p_data->>'email','phone',p_data->>'phone','childName',p_data->>'childName','instrument',p_data->>'instrument','source','Guardian referral','status','new','arrivedAt',now(),'owner',coalesce(t.name,'Unassigned Sales'),'notes',notes,'referralFrom',(select email from public.pw_profiles where id=auth.uid())));
  insert into public.pw_referral_requests(parent_id,lead_id) values(auth.uid(),pid) returning id into uid;
 elsif p_action='observe' then
  select * into t from public.pw_profiles where id=(p_data->>'staffId')::uuid;
  if t.id is null or not coalesce((is_owner or (t.qc_id=auth.uid() and t.id<>auth.uid()) or (public.pw_has_permission('reports.learning') and t.id<>auth.uid())),false) then
    raise exception 'Independent assigned supervisor required' using errcode='42501';
  end if;
  insert into public.pw_quality_observations(staff_id,reviewer_id,kind,score,notes) values(t.id,auth.uid(),p_data->>'kind',(p_data->>'score')::integer,notes) returning id into uid;
 else
  select * into l from public.pw_leads where id=p_data->>'id' for update;
  if l.id is null or not (is_owner or public.pw_has_permission('workspace.management') or public.pw_has_permission('workspace.leads') or l.owner_id=auth.uid()) then
    raise exception 'Lead is outside your portfolio' using errcode='42501';
  end if;
  if p_action='lead_assign' then
   if not (is_owner or public.pw_has_permission('workspace.management')) then raise exception 'Management assigns leads' using errcode='42501';end if;
   select * into t from public.pw_profiles where id=(p_data->>'staffId')::uuid and status='active'
     and (role='sales_marketing' or department='Growth & Admissions' or exists(select 1 from public.pw_roles ro where ro.code=role and 'workspace.leads'=any(ro.permissions)));
   if t.id is null then raise exception 'Active Sales rep required' using errcode='23514';end if;
   update public.pw_leads set owner_id=t.id,payload=payload||jsonb_build_object('owner',t.name) where id=l.id;
  elsif p_action='trial' then
   if not (is_owner or public.pw_has_permission('workspace.management')) or l.trial_lesson_id is not null then raise exception 'Management assigns one verified trial' using errcode='42501';end if;
   select * into s from public.pw_students where id=p_data->>'studentId';
   if s.id is null or not public.pw_can_student(s.id) or s.payload->>'status'<>'active' or s.parent_id is null or lower((select email from public.pw_profiles where id=s.parent_id))<>lower(l.payload->>'email') then raise exception 'Trial child must be linked to this lead parent' using errcode='23514';end if;
   if(p_data->>'at')::timestamptz<=now()
     or not exists(
       select 1 from public.pw_profiles p
       join public.pw_roles ro on ro.code = p.role
       where p.id=(p_data->>'teacherId')::uuid and p.status='active'
         and (ro.department='Music Education' or p.role in ('teacher','qc') or 'workspace.learning'=any(ro.permissions))
     ) or not exists(
       select 1 from public.pw_profiles p
       join public.pw_roles ro on ro.code = p.role
       where p.id=(p_data->>'adminId')::uuid and p.status='active'
         and (ro.department<>'Music Education' or p.role in ('admin','head_admin') or 'workspace.management'=any(ro.permissions))
     ) then raise exception 'Future trial and active compatible staff required' using errcode='23514';end if;
   pid:='trial_'||gen_random_uuid()::text;
   insert into public.pw_lessons(id,student_id,teacher_id,admin_id,payload) values(pid,s.id,(p_data->>'teacherId')::uuid,(p_data->>'adminId')::uuid,jsonb_build_object('id',pid,'studentId',s.id,'studentName',s.payload->>'name','teacherName',(select name from public.pw_profiles where id=(p_data->>'teacherId')::uuid),'adminName',(select name from public.pw_profiles where id=(p_data->>'adminId')::uuid),'title','Verified introductory trial','instrument',s.payload->>'instrument','startsAt',p_data->>'at','studentTimezone',s.payload->>'timezone','status','scheduled','kind','trial','notes',notes,'nextTopics','','durationMinutes',60));
   update public.pw_leads set trial_student_id=s.id,trial_lesson_id=pid,payload=payload||jsonb_build_object('status','trial_booked','teacherName',(select name from public.pw_profiles where id=(p_data->>'teacherId')::uuid),'adminName',(select name from public.pw_profiles where id=(p_data->>'adminId')::uuid)) where id=l.id;
  elsif p_action='convert' then
   if not (is_owner or public.pw_has_permission('workspace.leads')) or l.trial_verified_at is null or l.converted_at is not null then raise exception 'Verified trial and Sales conversion required' using errcode='23514';end if;
   select * into s from public.pw_students where id=l.trial_student_id;
   if s.teacher_id is null or s.admin_id is null or not exists(select 1 from public.pw_payments where student_id=s.id and verified_at is not null and payload->>'status'='paid') or not exists(select 1 from public.pw_billing_contracts where student_id=s.id and active and not billing_hold) then raise exception 'Permanent staff, first verified payment and Finance billing handover required' using errcode='23514';end if;
   update public.pw_leads set converted_at=clock_timestamp(),payload=payload||jsonb_build_object('status','converted') where id=l.id;
  else raise exception 'Unknown action' using errcode='22023';end if;
 end if;
 insert into public.pw_operations_events(action,subject,actor,notes) values(p_action,coalesce(uid::text,p_data->>'id',p_data->>'staffId'),auth.uid(),notes);
 return jsonb_build_object('ok',true,'id',uid);
end $function$;

-- 4. Dynamic Media Action
CREATE OR REPLACE FUNCTION public.pw_media_action(p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r text := public.pw_role();
  is_owner boolean := (r in ('super_admin', 'owner'));
  has_curriculum boolean := (is_owner or public.pw_has_permission('workspace.curriculum'));
  s public.pw_students;
  f public.pw_files;
  m public.pw_media_reviews;
  sid text;
  uid uuid;
  reason text := btrim(coalesce(p_data->>'notes',''));
begin
 if not coalesce(public.pw_active() and public.pw_portal_allowed(),false) or length(reason)<5 then raise exception 'Active account and reason required' using errcode='42501';end if;
 if p_action='media_submit' then
  if r not in('super_admin','owner','teacher','qc','admin','head_admin','parent','student')
    and not (has_curriculum or exists (select 1 from public.pw_roles where code=r and is_staff=true)) then
    raise exception 'Portfolio participant required' using errcode='42501';
  end if;
  select * into f from public.pw_files where id=(p_data->>'fileId')::uuid and complete and category in('homework','practice') and (mime like 'video/%' or mime like 'audio/%' or mime in('image/jpeg','image/png','image/webp'));
  if f.id is null or not public.pw_file_allowed(f.category,f.target_id,false) then raise exception 'Actual accessible private media required' using errcode='42501';end if;
  if f.category='homework' then select student_id into sid from public.pw_homework where id=f.target_id;
  else select student_id into sid from public.pw_practice where id=f.target_id::uuid;end if;
  select * into s from public.pw_students where id=sid;
  if s.id is null or not public.pw_can_student(s.id) or not coalesce((s.payload->>'consent')::boolean,false) then raise exception 'Guardian social permission is absent' using errcode='23514';end if;
  insert into public.pw_media_reviews(student_id,file_id,submitted_by,notes) values(s.id,f.id,auth.uid(),reason) returning id into uid;
 else
  select * into m from public.pw_media_reviews where id=(p_data->>'id')::uuid for update;
  select * into s from public.pw_students where id=m.student_id;
  if m.id is null then raise exception 'Media record not found' using errcode='42501';end if;
  if p_action='media_review' then
   if not(is_owner or (public.pw_can_student(s.id) and has_curriculum)) or m.submitted_by=auth.uid() or m.status<>'pending' then
     raise exception 'Independent safety review required' using errcode='42501';
   end if;
   if not coalesce((p_data->>'safetyChecked')::boolean,false) then raise exception 'Record the child-safety check' using errcode='23514';end if;
   if(p_data->>'approve')::boolean and not coalesce((s.payload->>'consent')::boolean,false) then raise exception 'Current guardian permission required' using errcode='23514';end if;
   update public.pw_media_reviews set status=case when(p_data->>'approve')::boolean then 'approved' else 'rejected' end,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),notes=notes||E'\nSafety review: '||btrim(p_data->>'notes') where id=m.id;
  elsif p_action='media_publish' then
   if not (is_owner or has_curriculum or r='social_media') or m.status<>'approved' or not coalesce((s.payload->>'consent')::boolean,false) or(p_data->>'url')!~'^https://[^ /]+' then
     raise exception 'Approved consented media and actual HTTPS publication URL required' using errcode='23514';
   end if;
   update public.pw_media_reviews set status='published',published_url=p_data->>'url',notes=notes||E'\nPublication: '||btrim(p_data->>'notes') where id=m.id;
  elsif p_action='media_withdraw' then
   if not(is_owner or ((r in ('parent','student') or has_curriculum) and public.pw_can_student(s.id))) then
     raise exception 'Guardian or assigned reviewer required' using errcode='42501';
   end if;
   update public.pw_media_reviews set status='withdrawn',notes=notes||E'\nWithdrawal: '||btrim(p_data->>'notes') where id=m.id;
  else raise exception 'Unknown media action' using errcode='22023';end if;
  uid:=m.id;
 end if;
 insert into public.pw_operations_events(action,subject,actor,notes) values(p_action,uid::text,auth.uid(),reason);
 return jsonb_build_object('ok',true,'id',uid);
end $function$;

-- 5. Dynamic Salary Transition
CREATE OR REPLACE FUNCTION public.pw_salary_transition(p_id uuid, p_decision text, p_reason text DEFAULT ''::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare b public.pw_salary_batches; fresh jsonb; policy public.pw_settings; st record; item jsonb; auto boolean:=false; owner_id uuid;
begin
 select * into b from public.pw_salary_batches where id=p_id for update;
 if b.id is null then raise exception 'Batch not found' using errcode='40001'; end if;
 if p_decision='reject' then
  if public.pw_role() not in ('super_admin', 'owner') then raise exception 'Owner rejection required' using errcode='42501'; end if;
  if b.status<>'submitted' or length(trim(p_reason))<5 or length(p_reason)>2000 then raise exception 'Submitted batch and written reason required' using errcode='22023'; end if;
  update public.pw_salary_batches set status='rejected',closed_at=clock_timestamp(),revision=revision+1 where id=b.id;
  perform public.pw_salary_audit('salary_batch',b.id::text,'Owner rejected batch: '||trim(p_reason),null);
 elsif p_decision='approve' then
  if public.pw_role() not in ('super_admin', 'owner') then raise exception 'Owner approval required' using errcode='42501'; end if;
  if b.status<>'submitted' or b.submitted_by=auth.uid() then raise exception 'Maker-checker approval: submitter cannot approve own batch' using errcode='42501'; end if;
  fresh:=public.pw_calculate_salary(b.pay_date,null);
  for item in select * from jsonb_array_elements(fresh->'statements') loop
   select * into st from public.pw_salary_statements where batch_id=b.id and staff_id=(item->>'staffId')::uuid;
   if st.id is null or st.gross<>(item->>'gross')::numeric or st.net<>(item->>'net')::numeric+(select coalesce(sum((x->>'amount')::numeric*case when x->>'kind'='bonus' then 1 else -1 end),0) from jsonb_array_elements(st.adjustments) x)
   then raise exception 'Salary batch calculation drift detected; recalculate before approving' using errcode='40001'; end if;
  end loop;
  select * into policy from public.pw_settings where singleton;
  if coalesce((policy.settings->'payroll'->>'autoDisburseOnApprove')::boolean,false) then
   select id into owner_id from public.pw_profiles where role in ('super_admin', 'owner') and status='active' order by id limit 1;
   auto:=true;
   update public.pw_salary_statements set paid_at=clock_timestamp(),paid_by=owner_id,transfer_reference='AUTO-DISBURSE-'||b.pay_date::text where batch_id=b.id and paid_at is null;
   update public.pw_salary_batches set status='paid',approved_by=auth.uid(),approved_at=clock_timestamp(),closed_at=clock_timestamp(),revision=revision+1 where id=b.id;
   perform public.pw_salary_audit('salary_batch',b.id::text,'Owner approved salary batch with auto-disbursement policy',null);
  else
   update public.pw_salary_batches set status='approved',approved_by=auth.uid(),approved_at=clock_timestamp(),revision=revision+1 where id=b.id;
   perform public.pw_salary_audit('salary_batch',b.id::text,'Owner approved salary batch',null);
  end if;
 else raise exception 'Invalid decision' using errcode='22023'; end if;
end $function$;

-- 6. Dynamic Leave Action
CREATE OR REPLACE FUNCTION public.pw_leave_action(p_action text, p_id uuid DEFAULT NULL::uuid, p_staff uuid DEFAULT NULL::uuid, p_route text DEFAULT NULL::text, p_kind text DEFAULT NULL::text, p_start timestamp with time zone DEFAULT NULL::timestamp with time zone, p_end timestamp with time zone DEFAULT NULL::timestamp with time zone, p_reason text DEFAULT NULL::text, p_student text DEFAULT NULL::text, p_cover uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  l public.pw_leaves;
  s public.pw_profiles;
  c public.pw_profiles;
  k text;
  child public.pw_students;
  r text := public.pw_role();
  is_owner boolean := (r in ('super_admin', 'owner'));
  has_leave_mgmt boolean := (is_owner or public.pw_has_permission('workspace.leave') or public.pw_has_permission('workspace.management'));
  has_hr boolean := (is_owner or public.pw_has_permission('workspace.hiring') or public.pw_has_permission('workspace.leave'));
begin
 if not public.pw_active() or (r in('parent','student') and p_action='request' and p_staff is null)
 then raise exception 'Active staff required' using errcode='42501';end if;
 if p_action='request' then
  p_staff:=coalesce(p_staff,auth.uid());
  if p_staff<>auth.uid() and not (public.pw_leave_manages(p_staff) or has_leave_mgmt) then raise exception 'Staff management required' using errcode='42501';end if;
  select * into s from public.pw_profiles where id=p_staff for update;
  if s.status<>'active' or s.role in('parent','student') or s.id is null
   or p_kind not in('leave','exam_break','sick_leave')
   or p_start is null or p_end is null or p_start<clock_timestamp() or p_end<=p_start or p_end>p_start+interval '180 days'
   or length(trim(coalesce(p_reason,''))) not between 5 and 2000 then raise exception 'Valid active staff, future interval and reason required' using errcode='22023';end if;
  if exists(select 1 from public.pw_leaves where staff_id=p_staff and state not in('rejected','cancelled','completed') and starts_at<p_end and ends_at>p_start)
  then raise exception 'Overlapping leave request' using errcode='23514';end if;
  insert into public.pw_leaves(staff_id,submitted_by,route,kind,starts_at,ends_at,reason) values(p_staff,auth.uid(),p_route,p_kind,p_start,p_end,trim(p_reason)) returning id into p_id;
  perform public.pw_leave_audit(p_id,'Leave requested via '||p_route);return p_id;
 end if;
 select * into l from public.pw_leaves where id=p_id for update;
 if l.id is null or not public.pw_leave_reads(l.id) then raise exception 'Leave unavailable' using errcode='42501';end if;
 select * into s from public.pw_profiles where id=l.staff_id;
 if p_action='forward' then
  if not (has_leave_mgmt or (public.pw_leave_manages(l.staff_id) and l.state='submitted'))
  then raise exception 'Management forwarding required' using errcode='42501';end if;
  update public.pw_leaves set state='forwarded' where id=l.id;
 elsif p_action in('hr_approve','reject') then
  if not (has_hr or has_leave_mgmt) or l.staff_id=auth.uid() or l.state not in('submitted','forwarded')
   or(l.route='head_admin' and l.state<>'forwarded' and not is_owner) then raise exception 'Independent review required' using errcode='42501';end if;
  if length(trim(coalesce(p_reason,'')))<5 or l.starts_at<=clock_timestamp() then raise exception 'Review reason and future start required' using errcode='22023';end if;
  update public.pw_leaves set state=case p_action when 'reject' then 'rejected' else 'hr_approved' end,hr_by=auth.uid(),hr_at=clock_timestamp(),decision_reason=trim(p_reason) where id=l.id;
 elsif p_action='plan' then
  if not (has_leave_mgmt or (public.pw_leave_manages(l.staff_id) and l.state='hr_approved')) or l.staff_id=auth.uid()
  then raise exception 'HR-approved management planning required' using errcode='42501';end if;
  select * into child from public.pw_students where id=p_student for update;
  select * into c from public.pw_profiles where id=p_cover for update;
  k := case when child.teacher_id = l.staff_id then 'teacher' when child.admin_id = l.staff_id then 'admin' else null end;
  if k is null or child.id is null or c.status<>'active' or c.id=l.staff_id or
    (k='teacher' and (child.teacher_id<>l.staff_id or not (c.role in ('teacher','qc') or exists (select 1 from public.pw_roles ro where ro.code=c.role and (ro.department='Music Education' or 'workspace.learning'=any(ro.permissions)))))) or
    (k='admin' and (child.admin_id<>l.staff_id or not (c.role in ('admin','head_admin') or exists (select 1 from public.pw_roles ro where ro.code=c.role and (ro.department<>'Music Education' or 'workspace.management'=any(ro.permissions))))))
  then raise exception 'Compatible assigned learner and active covering staff required' using errcode='22023';end if;
  if exists(select 1 from public.pw_leaves where staff_id=c.id and state not in('rejected','cancelled','completed') and starts_at<l.ends_at and ends_at>l.starts_at)
   or exists(select 1 from public.pw_leave_covers x join public.pw_leaves y on y.id=x.leave_id where x.student_id=child.id and x.duty=k and y.id<>l.id and y.state not in('rejected','cancelled','completed') and y.starts_at<l.ends_at and y.ends_at>l.starts_at)
  then raise exception 'Covering staff or learner already has overlapping leave/cover' using errcode='23514';end if;
  if k='admin' and exists(select 1 from public.pw_leave_covers x join public.pw_students a on a.id=x.student_id where x.leave_id=l.id and x.duty=k and a.parent_id=child.parent_id and x.cover_id<>c.id)
  then raise exception 'A family portfolio must remain with one covering administrator' using errcode='23514';end if;
  insert into public.pw_leave_covers(leave_id,student_id,cover_id,duty,original_id,created_by) values(l.id,child.id,c.id,k,l.staff_id,auth.uid())
  on conflict(leave_id,student_id,duty) do update set cover_id=excluded.cover_id,created_by=excluded.created_by,created_at=clock_timestamp();
 elsif p_action='finalize' then
  if not (has_leave_mgmt or (public.pw_leave_manages(l.staff_id) and l.state='hr_approved')) or l.staff_id=auth.uid()
   then raise exception 'Independent management finalization required' using errcode='42501';end if;
  if exists(select 1 from public.pw_leave_covers x join public.pw_leaves y on y.id=x.leave_id where x.cover_id=l.staff_id and y.state in('approved','active') and y.starts_at<l.ends_at and y.ends_at>l.starts_at) then raise exception 'Existing covering duties must be resolved before this leave is activated' using errcode='23514';end if;
  if l.starts_at<=clock_timestamp() then raise exception 'Leave must be ready before it starts' using errcode='23514';end if;
  if exists(select 1 from public.pw_students a where a.payload->>'status'='active' and (a.teacher_id=s.id or a.admin_id=s.id) and not exists(select 1 from public.pw_leave_covers x where x.leave_id=l.id and x.student_id=a.id))
  then raise exception 'Every active learner needs a covering assignment' using errcode='23514';end if;
  update public.pw_leaves set state='approved',head_by=auth.uid(),approved_at=clock_timestamp() where id=l.id;
  perform public.pw_apply_leave_lessons(l.id);
 elsif p_action='cancel' then
  if not(is_owner or (l.staff_id=auth.uid() and l.state in('submitted','forwarded')) or (has_hr and l.state in('submitted','forwarded','hr_approved')))
   or l.state in('cancelled','completed','rejected') or length(trim(coalesce(p_reason,'')))<5 then raise exception 'Authorized cancellation and reason required' using errcode='42501';end if;
  update public.pw_leaves set state='cancelled',closed_at=clock_timestamp(),decision_reason=trim(p_reason) where id=l.id;
  perform public.pw_restore_leave_lessons(l.id);
 else raise exception 'Unknown leave action' using errcode='22023';
 end if;
 perform public.pw_leave_audit(l.id,'Leave: '||p_action);return l.id;
end $function$;

NOTIFY pgrst, 'reload schema';
