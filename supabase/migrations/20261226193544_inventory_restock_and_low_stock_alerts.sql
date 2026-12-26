alter table public.inventory
  add column if not exists low_stock_threshold_milli bigint not null default 2000;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.inventory'::regclass
      and conname='inventory_low_stock_threshold_nonnegative'
  ) then
    alter table public.inventory
      add constraint inventory_low_stock_threshold_nonnegative
      check (low_stock_threshold_milli >= 0);
  end if;
end
$$;

comment on column public.inventory.low_stock_threshold_milli is
  'Branch-specific low-stock alert threshold in thousandths of a unit; default is 2 units.';

create or replace function private.smsm_restock_product(
  p_user_id text,
  p_branch_id text,
  p_product_id text,
  p_quantity_milli bigint,
  p_note text default null
)
returns jsonb
language plpgsql
security invoker
set search_path to ''
as $function$
declare
  v_user public.users%rowtype;
  v_product public.products%rowtype;
  v_quantity bigint;
  v_movement_id text := pg_catalog.gen_random_uuid()::text;
  v_note text := nullif(pg_catalog.btrim(coalesce(p_note,'')),'');
begin
  select * into v_user
  from public.users
  where id=p_user_id and is_active=1;

  if not found then raise exception 'الحساب غير نشط'; end if;
  if v_user.role not in ('owner','system_manager') then
    raise exception 'إضافة كميات المخزون متاحة للإدارة فقط';
  end if;
  if not exists(select 1 from public.branches where id=p_branch_id and is_active=1) then
    raise exception 'الفرع غير نشط';
  end if;
  select * into v_product from public.products where id=p_product_id and is_active=1;
  if not found then raise exception 'المنتج غير موجود أو غير نشط'; end if;
  if p_quantity_milli is null or p_quantity_milli<=0 or p_quantity_milli>10000000000000 then
    raise exception 'الكمية المضافة غير صحيحة';
  end if;
  if pg_catalog.length(coalesce(v_note,''))>180 then raise exception 'الملاحظة طويلة'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(p_branch_id||':'||p_product_id));

  insert into public.inventory(branch_id,product_id,quantity_milli,updated_at)
  values(p_branch_id,p_product_id,0,pg_catalog.now()::text)
  on conflict(branch_id,product_id) do nothing;

  update public.inventory
  set quantity_milli=quantity_milli+p_quantity_milli,
      updated_at=pg_catalog.now()::text
  where branch_id=p_branch_id and product_id=p_product_id
  returning quantity_milli into v_quantity;

  insert into public.stock_movements
    (id,branch_id,product_id,movement_type,quantity_milli,note,created_by,created_at)
  values
    (v_movement_id,p_branch_id,p_product_id,'purchase',p_quantity_milli,
     coalesce(v_note,'إضافة كمية للمخزون'),p_user_id,pg_catalog.now()::text);

  return pg_catalog.jsonb_build_object(
    'product_id',p_product_id,
    'branch_id',p_branch_id,
    'added_quantity_milli',p_quantity_milli,
    'quantity_milli',v_quantity,
    'movement_id',v_movement_id
  );
end;
$function$;

create or replace function public.smsm_restock_product(
  p_user_id text,
  p_branch_id text,
  p_product_id text,
  p_quantity_milli bigint,
  p_note text default null
)
returns jsonb
language sql
security invoker
set search_path to ''
as $function$
  select private.smsm_restock_product($1,$2,$3,$4,$5);
$function$;

revoke all on function private.smsm_restock_product(text,text,text,bigint,text) from public, anon, authenticated;
revoke all on function public.smsm_restock_product(text,text,text,bigint,text) from public, anon, authenticated;
grant execute on function private.smsm_restock_product(text,text,text,bigint,text) to service_role;
grant execute on function public.smsm_restock_product(text,text,text,bigint,text) to service_role;
