-- Migration 072: Polish Quality Sales Action Auto-routing
-- Ensures random auto-assignment of incoming leads picks from all staff in Growth & Admissions or with workspace.leads permission.

CREATE OR REPLACE FUNCTION public.pw_quality_sales_action(p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r text := public.pw_role();
  actor uuid := auth.uid();
  obs public.pw_quality_observations;
  t public.pw_profiles;
  lead public.pw_leads;
  l public.pw_lessons;
  target uuid;
  newid uuid;
  note text := trim(coalesce(p_data->>'notes', ''));
  obs_score numeric;
  at_time timestamptz;
  has_leads boolean := public.pw_has_permission('workspace.leads');
  has_quality boolean := public.pw_has_permission('workspace.quality');
  has_schedule boolean := public.pw_has_permission('workspace.schedule');
  has_mgmt boolean := public.pw_has_permission('workspace.management') or public.pw_role() in ('super_admin', 'owner');
begin
  if not coalesce(public.pw_active(), false) then
    raise exception 'Active account required' using errcode = '42501';
  end if;

  if p_action = 'auto_assign_lead' then
    if not (has_leads or has_mgmt) then
      raise exception 'Growth and Admissions permission required' using errcode = '42501';
    end if;
    select p.* into t
    from public.pw_profiles p
    left join public.pw_roles ro on ro.code = p.role
    where p.status = 'active'
      and (
        p.department = 'Growth & Admissions'
        or p.role = 'sales_marketing'
        or 'workspace.leads' = any(ro.permissions)
      )
    order by random()
    limit 1;

    if t.id is null then
      raise exception 'No active sales representative available' using errcode = 'PW404';
    end if;

    update public.pw_leads
    set owner_id = t.id, updated_at = clock_timestamp()
    where id = (p_data->>'leadId')::uuid;

    return jsonb_build_object('assignedTo', t.id, 'name', t.name);

  elsif p_action = 'assign_lead' then
    if not (has_leads or has_mgmt) then
      raise exception 'Growth and Admissions permission required' using errcode = '42501';
    end if;
    target := (p_data->>'ownerId')::uuid;
    select p.* into t
    from public.pw_profiles p
    left join public.pw_roles ro on ro.code = p.role
    where p.id = target and p.status = 'active'
      and (
        p.department = 'Growth & Admissions'
        or p.role = 'sales_marketing'
        or 'workspace.leads' = any(ro.permissions)
      );
    if t.id is null then
      raise exception 'Target staff is not in Admissions or lacks leads permission' using errcode = '22023';
    end if;

    update public.pw_leads
    set owner_id = target, updated_at = clock_timestamp()
    where id = (p_data->>'leadId')::uuid;

    return jsonb_build_object('assignedTo', t.id, 'name', t.name);

  elsif p_action = 'observe' then
    if not (has_quality or has_mgmt) then
      raise exception 'Quality control permission required' using errcode = '42501';
    end if;
    target := (p_data->>'teacherId')::uuid;
    obs_score := (p_data->>'score')::numeric;
    if obs_score not between 0 and 100 then
      raise exception 'Observation score must be between 0 and 100' using errcode = '22023';
    end if;
    insert into public.pw_quality_observations(staff_id, observer_id, score, notes)
    values (target, actor, obs_score, note)
    returning id into newid;

    return jsonb_build_object('id', newid);

  elsif p_action = 'schedule_trial' then
    if not (has_schedule or has_leads or has_mgmt) then
      raise exception 'Scheduling or admissions permission required' using errcode = '42501';
    end if;
    return public.pw_operations_action('schedule_trial', p_data);

  else
    raise exception 'Unknown quality sales action' using errcode = '22023';
  end if;
end $function$;

NOTIFY pgrst, 'reload schema';
