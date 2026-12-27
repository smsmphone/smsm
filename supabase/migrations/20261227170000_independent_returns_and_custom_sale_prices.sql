alter table public.sale_returns alter column sale_id drop not null;
alter table public.sale_return_items alter column sale_item_id drop not null;
alter table public.sale_returns add column if not exists invoice_number text;
update public.sale_returns set invoice_number='RET-'||upper(substr(replace(id,'-',''),1,8)) where invoice_number is null;
alter table public.sale_returns alter column invoice_number set default ('RET-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8)));
alter table public.sale_returns alter column invoice_number set not null;
create unique index if not exists sale_returns_invoice_number_uidx on public.sale_returns(invoice_number);
alter table public.sale_return_items add column if not exists product_name_snapshot text;
alter table public.sale_return_items add column if not exists unit_price_minor bigint;

create or replace function public.smsm_create_independent_return(
 p_user_id text,p_branch_id text,p_items jsonb,p_note text default null
) returns jsonb language plpgsql security invoker set search_path=''
as $function$
declare
 v_user public.users%rowtype; v_product public.products%rowtype; v_item jsonb;
 v_qty bigint; v_price bigint; v_amount bigint; v_total bigint:=0;
 v_return_id text:=gen_random_uuid()::text; v_invoice text; v_balance bigint;
begin
 select * into v_user from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 if v_user.role='employee' and v_user.branch_id is distinct from p_branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if v_user.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if not exists(select 1 from public.branches where id=p_branch_id and is_active=1) then raise exception 'الفرع غير نشط'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>50 then raise exception 'أضف صنفًا واحدًا على الأقل للمرتجع'; end if;
 if (select count(*) from jsonb_array_elements(p_items))<>(select count(distinct value->>'product_id') from jsonb_array_elements(p_items)) then raise exception 'لا تكرر المنتج نفسه في المرتجع'; end if;
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_qty:=(v_item->>'quantity_milli')::bigint; v_price:=(v_item->>'unit_price_minor')::bigint;
  if v_qty<=0 or v_qty>1000000000 or v_price<=0 or v_price>100000000000 then raise exception 'راجع الكمية وسعر المرتجع'; end if;
  select * into v_product from public.products where id=v_item->>'product_id' and is_active=1;
  if not found then raise exception 'أحد المنتجات غير متاح'; end if;
  v_amount:=round(v_qty::numeric*v_price::numeric/1000)::bigint;
  if v_amount<=0 then raise exception 'قيمة المرتجع غير صحيحة'; end if;
  v_total:=v_total+v_amount;
 end loop;
 perform pg_advisory_xact_lock(hashtext(p_branch_id||':accessory'));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into v_balance from public.cash_movements where branch_id=p_branch_id and drawer_key='accessory';
 if v_balance<v_total then raise exception 'رصيد درج الإكسسوارات لا يكفي لصرف قيمة المرتجع'; end if;
 v_invoice:='RET-'||to_char(now() at time zone 'utc','YYYYMMDD-HH24MISS')||'-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,5));
 insert into public.sale_returns(id,sale_id,branch_id,invoice_number,total_minor,note,created_by)
 values(v_return_id,null,p_branch_id,v_invoice,v_total,nullif(trim(coalesce(p_note,'')),''),p_user_id);
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_qty:=(v_item->>'quantity_milli')::bigint; v_price:=(v_item->>'unit_price_minor')::bigint;
  select * into v_product from public.products where id=v_item->>'product_id';
  v_amount:=round(v_qty::numeric*v_price::numeric/1000)::bigint;
  insert into public.sale_return_items(id,return_id,sale_item_id,product_id,quantity_milli,amount_minor,product_name_snapshot,unit_price_minor)
  values(gen_random_uuid()::text,v_return_id,null,v_product.id,v_qty,v_amount,v_product.name,v_price);
  insert into public.inventory(branch_id,product_id,quantity_milli,updated_at)
  values(p_branch_id,v_product.id,v_qty,now()::text)
  on conflict(branch_id,product_id) do update set quantity_milli=public.inventory.quantity_milli+excluded.quantity_milli,updated_at=excluded.updated_at;
  insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
  values(gen_random_uuid()::text,p_branch_id,v_product.id,'return',v_qty,v_return_id,'مرتجع مستقل '||v_invoice,p_user_id);
 end loop;
 insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
 values(gen_random_uuid()::text,p_branch_id,'refund',v_total,'صرف قيمة مرتجع مستقل '||v_invoice,v_return_id,p_user_id,'accessory');
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,p_branch_id,p_user_id,'create','independent_return',v_return_id,jsonb_build_object('invoice_number',v_invoice,'amount_minor',v_total,'items',p_items,'note',p_note)::text);
 return jsonb_build_object('ok',true,'return_id',v_return_id,'invoice_number',v_invoice,'amount_minor',v_total);
end;
$function$;
revoke all on function public.smsm_create_independent_return(text,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.smsm_create_independent_return(text,text,jsonb,text) to service_role;

create or replace function public.smsm_create_sale_with_custom_prices(
 p_user_id text,p_branch_id text,p_payment_method text,p_customer_name text,p_note text,p_items jsonb
) returns jsonb language plpgsql security invoker set search_path=''
as $function$
declare
 v_user public.users%rowtype; v_product public.products%rowtype; v_sale_id text:=gen_random_uuid()::text;
 v_invoice text:=to_char(now() at time zone 'utc','YYYYMMDD-HH24MISS')||'-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,6));
 v_subtotal bigint:=0; v_item jsonb; v_qty bigint; v_price bigint; v_line bigint; v_available bigint;
begin
 select * into v_user from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 if v_user.role='employee' and v_user.branch_id is distinct from p_branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if v_user.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if not exists(select 1 from public.branches where id=p_branch_id and is_active=1) then raise exception 'الفرع غير نشط'; end if;
 if coalesce(p_payment_method,'cash')<>'cash' then raise exception 'البيع النقدي فقط متاح حاليًا'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>100 then raise exception 'أضف صنفًا واحدًا على الأقل'; end if;
 if (select count(*) from jsonb_array_elements(p_items))<>(select count(distinct value->>'product_id') from jsonb_array_elements(p_items)) then raise exception 'لا تكرر المنتج نفسه في أكثر من سطر'; end if;
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_qty:=(v_item->>'quantity_milli')::bigint;
  select * into v_product from public.products where id=v_item->>'product_id' and is_active=1;
  if not found then raise exception 'أحد المنتجات غير متاح'; end if;
  v_price:=coalesce(nullif(v_item->>'unit_price_minor','')::bigint,v_product.default_price_minor);
  if v_qty<=0 or v_qty>1000000000 or v_price<0 or v_price>100000000000 then raise exception 'الكمية أو سعر البيع غير صحيح'; end if;
  v_line:=round(v_qty::numeric*v_price::numeric/1000)::bigint; v_subtotal:=v_subtotal+v_line;
  select quantity_milli into v_available from public.inventory where branch_id=p_branch_id and product_id=v_product.id for update;
  if coalesce(v_available,0)<v_qty then raise exception 'الرصيد غير كافٍ للمنتج: %',v_product.name; end if;
 end loop;
 insert into public.sales(id,branch_id,invoice_number,status,subtotal_minor,discount_minor,total_minor,paid_minor,payment_method,customer_name,note,created_by)
 values(v_sale_id,p_branch_id,v_invoice,'completed',v_subtotal,0,v_subtotal,v_subtotal,'cash',nullif(trim(coalesce(p_customer_name,'')),''),nullif(trim(coalesce(p_note,'')),''),p_user_id);
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_qty:=(v_item->>'quantity_milli')::bigint;
  select * into v_product from public.products where id=v_item->>'product_id' and is_active=1;
  v_price:=coalesce(nullif(v_item->>'unit_price_minor','')::bigint,v_product.default_price_minor);
  v_line:=round(v_qty::numeric*v_price::numeric/1000)::bigint;
  update public.inventory set quantity_milli=quantity_milli-v_qty,updated_at=now()::text where branch_id=p_branch_id and product_id=v_product.id and quantity_milli>=v_qty;
  if not found then raise exception 'الرصيد تغير أثناء البيع؛ أعد المحاولة'; end if;
  insert into public.sale_items(id,sale_id,product_id,product_name_snapshot,quantity_milli,unit_price_minor,discount_minor,line_total_minor)
  values(gen_random_uuid()::text,v_sale_id,v_product.id,v_product.name,v_qty,v_price,0,v_line);
  insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
  values(gen_random_uuid()::text,p_branch_id,v_product.id,'sale',-v_qty,v_sale_id,'بيع فاتورة '||v_invoice,p_user_id);
 end loop;
 if v_subtotal>0 then
  insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
  values(gen_random_uuid()::text,p_branch_id,'sale_income',v_subtotal,'تحصيل فاتورة '||v_invoice,v_sale_id,p_user_id,'accessory');
 end if;
 return jsonb_build_object('ok',true,'sale_id',v_sale_id,'invoice_number',v_invoice,'subtotal_minor',v_subtotal,'total_minor',v_subtotal,'paid_minor',v_subtotal);
end;
$function$;
revoke all on function public.smsm_create_sale_with_custom_prices(text,text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.smsm_create_sale_with_custom_prices(text,text,text,text,text,jsonb) to service_role;
