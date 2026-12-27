create or replace function private.smsm_update_drawer_movement(
  p_user_id text,
  p_movement_id text,
  p_drawer_key text,
  p_movement_type text,
  p_amount_minor bigint,
  p_description text
) returns jsonb
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_user public.users%rowtype;
  v_movement public.cash_movements%rowtype;
  v_old_balance bigint;
  v_new_balance bigint;
  v_effect bigint;
begin
  select * into v_user from public.users where id=p_user_id and is_active=1;
  if not found then raise exception 'الحساب غير نشط'; end if;
  select * into v_movement from public.cash_movements where id=p_movement_id for update;
  if not found then raise exception 'الحركة غير موجودة'; end if;
  if v_user.role='employee' and v_user.branch_id is distinct from v_movement.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
  if not exists(select 1 from public.branches where id=v_movement.branch_id and is_active=1) then raise exception 'الفرع غير نشط'; end if;
  if v_movement.movement_type not in ('deposit','withdrawal') then raise exception 'يمكن تعديل حركات السحب والإيداع فقط'; end if;
  if p_drawer_key not in ('basic','accessory','transaction_profit','maintenance') then raise exception 'الدرج غير صحيح'; end if;
  if p_movement_type not in ('deposit','withdrawal') or p_amount_minor is null or p_amount_minor<=0 or p_amount_minor>100000000000 then raise exception 'المبلغ أو نوع الحركة غير صحيح'; end if;
  if coalesce(length(trim(p_description)),0)>180 then raise exception 'الوصف طويل'; end if;
  perform pg_advisory_xact_lock(hashtext(v_movement.branch_id||':'||least(v_movement.drawer_key,p_drawer_key)));
  perform pg_advisory_xact_lock(hashtext(v_movement.branch_id||':'||greatest(v_movement.drawer_key,p_drawer_key)));
  select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
  into v_old_balance from public.cash_movements where branch_id=v_movement.branch_id and drawer_key=v_movement.drawer_key and id<>p_movement_id;
  v_effect:=case when p_movement_type='deposit' then p_amount_minor else -p_amount_minor end;
  select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
  into v_new_balance from public.cash_movements where branch_id=v_movement.branch_id and drawer_key=p_drawer_key and id<>p_movement_id;
  if v_new_balance+v_effect<0 then raise exception 'المبلغ أكبر من رصيد الدرج الحالي'; end if;
  update public.cash_movements set drawer_key=p_drawer_key,movement_type=p_movement_type,amount_minor=p_amount_minor,description=coalesce(nullif(trim(p_description),''),'حركة درج') where id=p_movement_id;
  insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
  values(gen_random_uuid()::text,v_movement.branch_id,p_user_id,'update','drawer_movement',p_movement_id,
   jsonb_build_object('before',jsonb_build_object('drawer_key',v_movement.drawer_key,'movement_type',v_movement.movement_type,'amount_minor',v_movement.amount_minor,'description',v_movement.description),
   'after',jsonb_build_object('drawer_key',p_drawer_key,'movement_type',p_movement_type,'amount_minor',p_amount_minor,'description',p_description),
   'balance_before_minor',v_new_balance,'balance_after_minor',v_new_balance+v_effect)::text);
  return jsonb_build_object('ok',true,'movement_id',p_movement_id,'drawer_key',p_drawer_key,'balance_after_minor',v_new_balance+v_effect);
end;
$function$;

create or replace function public.smsm_update_drawer_movement(
  p_user_id text,p_movement_id text,p_drawer_key text,p_movement_type text,p_amount_minor bigint,p_description text
) returns jsonb language sql security invoker set search_path=''
as $function$
 select private.smsm_update_drawer_movement(p_user_id,p_movement_id,p_drawer_key,p_movement_type,p_amount_minor,p_description);
$function$;

revoke all on function private.smsm_update_drawer_movement(text,text,text,text,bigint,text) from public,anon,authenticated;
revoke all on function public.smsm_update_drawer_movement(text,text,text,text,bigint,text) from public,anon,authenticated;
grant execute on function private.smsm_update_drawer_movement(text,text,text,text,bigint,text) to service_role;
grant execute on function public.smsm_update_drawer_movement(text,text,text,text,bigint,text) to service_role;
