-- Customer product feedback row-level-security smoke test.
begin;

set local role authenticated;
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',true);

insert into public.ep_product_feedback(feedback_type,rating,message)
values('feature',5,'Please add a team calendar view.');

do $$
declare v_count integer;
begin
  select count(*) into v_count from public.ep_product_feedback;
  if v_count<>1 then
    raise exception 'Feedback owner cannot read own feedback row.';
  end if;
  begin
    insert into public.ep_product_feedback(user_id,feedback_type,message)
    values('20000000-0000-4000-8000-000000000001','bug','Attempted cross-user feedback insertion.');
    raise exception 'Authenticated user inserted feedback for another account.';
  exception when insufficient_privilege then null;
  end;
end
$$;

select set_config('request.jwt.claim.sub','20000000-0000-4000-8000-000000000001',true);
do $$
declare v_count integer;
begin
  select count(*) into v_count from public.ep_product_feedback;
  if v_count<>0 then
    raise exception 'Feedback rows are not isolated by user.';
  end if;
end
$$;

reset role;
do $$
begin
  if has_table_privilege('anon','public.ep_product_feedback','SELECT')
     or has_table_privilege('anon','public.ep_product_feedback','INSERT')
     or not has_table_privilege('service_role','public.ep_product_feedback','SELECT') then
    raise exception 'Product feedback table permissions are too broad or too narrow.';
  end if;
end
$$;

rollback;
