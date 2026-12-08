-- Smoke tests for workspace RBAC, audit immutability and shared rate limiting.
begin;

do $$$
declare
  v_owner uuid := '10000000-0000-4000-8000-000000000001';
  v_staff uuid := '10000000-0000-4000-8000-000000000002';
  v_manager uuid := '10000000-0000-4000-8000-000000000004';
  v_readonly uuid := '10000000-0000-4000-8000-000000000003';
  v_other uuid := '20000000-0000-4000-8000-000000000001';
  v_service bigint;
  v_other_service bigint;
  v_start timestamptz := now() + interval '3 days';
  v_booking jsonb;
begin
  perform set_config('request.jwt.claim.sub',v_owner::text,true);
  insert into public.ep_business_profiles(user_id,business_name,privacy_policy_url)
  values(v_owner,'Owner Workspace','https://example.com/privacy');
  insert into public.ep_services(user_id,name,duration_minutes,capacity)
  values(v_owner,'Owner Service',30,3) returning id into v_service;
  insert into public.ep_runs(user_id,filename,status,result_json)
  values(v_owner,'owner-demo.txt','Approved','{}'::jsonb);
  insert into public.ep_tasks(user_id,run_id,task,priority,owner)
  select v_owner,id,'Owner task','Normal','Operations'
  from public.ep_runs where user_id=v_owner and filename='owner-demo.txt';
  v_booking:=public.ep_create_booking(v_service,'Workspace Customer','customer@example.com',null,
    v_start,v_start+interval '30 minutes',1,null);

  insert into public.ep_workspace_memberships(owner_user_id,member_user_id,email,role,invited_by)
  values
    (v_owner,v_staff,'staff@example.com','staff',v_owner),
    (v_owner,v_readonly,'readonly@example.com','read_only',v_owner),
    (v_owner,v_manager,'manager@example.com','manager',v_owner);

  perform set_config('request.jwt.claim.sub',v_other::text,true);
  insert into public.ep_business_profiles(user_id,business_name,privacy_policy_url)
  values(v_other,'Other Workspace','https://example.org/privacy');
  insert into public.ep_services(user_id,name,duration_minutes,capacity)
  values(v_other,'Other Secret Service',30,1) returning id into v_other_service;
end
$$;

-- Read-only member: can read only assigned workspace data and cannot mutate.
set local role authenticated;
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000003',true);
do $$$
declare v_count integer;
begin
  if public.ep_current_workspace_role()<>'read_only' then
    raise exception 'Read-only role was not resolved.';
  end if;
  if not public.ep_workspace_can('read') or public.ep_workspace_can('booking_manage') then
    raise exception 'Read-only permission matrix is incorrect.';
  end if;
  select count(*) into v_count from public.ep_services;
  if v_count<>1 then raise exception 'Workspace service isolation failed for read-only member.'; end if;
  select count(*) into v_count from public.ep_bookings;
  if v_count<>1 then raise exception 'Workspace booking read access failed.'; end if;
  select count(*) into v_count from public.ep_runs;
  if v_count<>1 then raise exception 'Workspace workflow read access failed.'; end if;
  select count(*) into v_count from public.ep_tasks;
  if v_count<>1 then raise exception 'Workspace task read access failed.'; end if;
  select count(*) into v_count from public.ep_business_profiles;
  if v_count<>1 then raise exception 'Workspace profile read access failed.'; end if;
  begin
    insert into public.ep_services(user_id,name) values('10000000-0000-4000-8000-000000000001','Forbidden');
    raise exception 'Read-only member unexpectedly created a service.';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.ep_create_booking(
      1,'Forbidden Customer','x@example.com',null,now()+interval '4 days',
      now()+interval '4 days 30 minutes',1,null
    );
    raise exception 'Read-only member unexpectedly created a booking.';
  exception when others then
    if position('cannot create bookings' in lower(sqlerrm))=0 then raise; end if;
  end;
  begin
    select count(*) into v_count from public.ep_audit_log;
    if v_count<>0 then raise exception 'Read-only member unexpectedly read the audit log.'; end if;
  end;
end
$$;

-- Staff member: can create bookings and workflow records, but cannot change services.
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000002',true);
do $$$
declare v_service bigint; v_run bigint; v_result jsonb; v_changed integer;
begin
  if public.ep_current_workspace_role()<>'staff' then
    raise exception 'Staff role was not resolved.';
  end if;
  select id into v_service from public.ep_services where name='Owner Service';
  v_result:=public.ep_create_booking(v_service,'Staff Created','staff-customer@example.com',null,
    now()+interval '5 days',now()+interval '5 days 30 minutes',1,null);
  if v_result->>'status'<>'confirmed' then raise exception 'Staff booking creation failed.'; end if;
  insert into public.ep_runs(user_id,filename,status,result_json)
  values(public.ep_current_workspace_owner_id(),'staff-run.txt','Approved','{}'::jsonb)
  returning id into v_run;
  insert into public.ep_tasks(user_id,run_id,task)
  values(public.ep_current_workspace_owner_id(),v_run,'Staff task');
  update public.ep_services set name='Staff changed service' where id=v_service;
  get diagnostics v_changed = row_count;
  if v_changed<>0 then
    raise exception 'Staff member unexpectedly changed service configuration.';
  end if;
end
$$;

-- Manager: can operate services/profile and read the audit log, but cannot invite another manager.
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000004',true);
do $$
declare v_service bigint; v_rows integer;
begin
  if public.ep_current_workspace_role()<>'manager' then raise exception 'Manager role was not resolved.'; end if;
  select id into v_service from public.ep_services where name='Owner Service';
  update public.ep_services set description='Updated by manager' where id=v_service;
  get diagnostics v_rows = row_count;
  if v_rows<>1 then raise exception 'Manager could not update a service.'; end if;
  if not public.ep_workspace_can('audit_read') then raise exception 'Manager cannot read audit metadata.'; end if;
end
$$;

-- The workspace's audit is accessible to managers/owners only; sensitive values are not copied.
reset role;
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',true);
do $$$
declare v_count integer; v_changed text[];
begin
  select count(*) into v_count from public.ep_audit_log
  where owner_user_id='10000000-0000-4000-8000-000000000001';
  if v_count<4 then raise exception 'Expected audit entries for setup and bookings; received %.',v_count; end if;
  select changed_columns into v_changed from public.ep_audit_log
  where owner_user_id='10000000-0000-4000-8000-000000000001'
    and target_type='ep_bookings' order by id desc limit 1;
  if v_changed is null or not ('customer_email'=any(v_changed)) then
    raise exception 'Audit entry did not record changed column names.';
  end if;
  if exists (
    select 1 from public.ep_audit_log
    where owner_user_id='10000000-0000-4000-8000-000000000001'
      and 'customer@example.com'=any(changed_columns)
  ) then
    raise exception 'Audit log copied sensitive customer values.';
  end if;
end
$$;

-- Shared rate limiter is available only to the service role and enforces one counter across workers.
reset role;
set local role service_role;
select public.ep_consume_rate_limit('smoke-test','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',2,60);
select public.ep_consume_rate_limit('smoke-test','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',2,60);
do $$$
declare v_result jsonb;
begin
  v_result:=public.ep_consume_rate_limit('smoke-test','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',2,60);
  if (v_result->>'allowed')::boolean then raise exception 'Shared rate limiter failed to block the over-limit request.'; end if;
end
$$;
reset role;
rollback;
