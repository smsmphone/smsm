CREATE OR REPLACE FUNCTION private.smsm_update_sale_invoice(p_user_id text, p_sale_id text, p_customer_name text, p_note text, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
  v_user public.users%rowtype;
  v_sale public.sales%rowtype;
  v_product public.products%rowtype;
  v_item jsonb;
  v_product_id text;
  v_old_qty bigint;
  v_new_qty bigint;
  v_delta_qty bigint;
  v_current_qty bigint;
  v_subtotal bigint := 0;
  v_new_total bigint := 0;
  v_delta_cash bigint;
  v_drawer_balance bigint;
  v_qty bigint;
  v_price bigint;
  v_line_total bigint;
  v_old_items jsonb;
  v_new_items jsonb := '[]'::jsonb;
begin
  select * into v_user from public.users where id=p_user_id and is_active=1;
  if not found then raise exception 'الحساب غير نشط'; end if;

  select * into v_sale from public.sales where id=p_sale_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  if v_user.role='employee' and v_user.branch_id is distinct from v_sale.branch_id then
    raise exception 'غير مسموح خارج فرعك';
  end if;
  if v_sale.status<>'completed' or v_sale.payment_method<>'cash' then
    raise exception 'لا يمكن تعديل أصناف فاتورة مرتجعة أو غير نقدية';
  end if;
  if exists(select 1 from public.sale_returns where sale_id=p_sale_id) then
    raise exception 'لا يمكن تعديل الأصناف بعد تسجيل مرتجع؛ عدّل بيانات العميل والملاحظات فقط';
  end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>50 then
    raise exception 'الفاتورة يجب أن تحتوي من صنف إلى 50 صنفًا';
  end if;
  if (select count(*) from jsonb_array_elements(p_items)) <>
     (select count(distinct value->>'product_id') from jsonb_array_elements(p_items)) then
    raise exception 'لا تكرر المنتج نفسه في أكثر من سطر';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'product_id',product_id,'product_name',product_name_snapshot,
    'quantity_milli',quantity_milli,'unit_price_minor',unit_price_minor,
    'discount_minor',discount_minor,'line_total_minor',line_total_minor
  ) order by product_name_snapshot),'[]'::jsonb)
  into v_old_items from public.sale_items where sale_id=p_sale_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id:=nullif(trim(v_item->>'product_id'),'');
    v_qty:=(v_item->>'quantity_milli')::bigint;
    v_price:=(v_item->>'unit_price_minor')::bigint;
    if v_product_id is null or v_qty<=0 or v_qty>1000000000 or v_price<0 or v_price>100000000000 then
      raise exception 'راجع المنتج والكمية والسعر';
    end if;
    select * into v_product from public.products where id=v_product_id and is_active=1;
    if not found then raise exception 'أحد المنتجات غير متاح'; end if;
    v_line_total:=round((v_qty::numeric*v_price::numeric)/1000)::bigint;
    v_subtotal:=v_subtotal+v_line_total;
    v_new_items:=v_new_items||jsonb_build_array(jsonb_build_object(
      'product_id',v_product.id,'product_name',v_product.name,
      'quantity_milli',v_qty,'unit_price_minor',v_price,
      'line_total_minor',v_line_total,
      'unit_cost_minor',coalesce((select si.unit_cost_minor from public.sale_items si where si.sale_id=p_sale_id and si.product_id=v_product.id limit 1),v_product.purchase_price_minor,0)
    ));
  end loop;

  if v_sale.discount_minor>v_subtotal then raise exception 'الخصم الحالي أكبر من إجمالي الأصناف بعد التعديل'; end if;
  v_new_total:=v_subtotal-v_sale.discount_minor;

  perform pg_advisory_xact_lock(hashtext(v_sale.branch_id||':invoice-stock:'||p_sale_id));
  for v_product_id in
    select product_id from public.sale_items where sale_id=p_sale_id
    union
    select value->>'product_id' from jsonb_array_elements(p_items)
    order by 1
  loop
    select coalesce(sum(quantity_milli),0) into v_old_qty
      from public.sale_items where sale_id=p_sale_id and product_id=v_product_id;
    select coalesce(sum((value->>'quantity_milli')::bigint),0) into v_new_qty
      from jsonb_array_elements(p_items) where value->>'product_id'=v_product_id;
    v_delta_qty:=v_old_qty-v_new_qty;
    if v_delta_qty<>0 then
      select quantity_milli into v_current_qty from public.inventory
        where branch_id=v_sale.branch_id and product_id=v_product_id for update;
      if not found then v_current_qty:=0; end if;
      if v_current_qty+v_delta_qty<0 then
        raise exception 'المخزون غير كافٍ لإتمام تعديل أحد الأصناف';
      end if;
      update public.inventory set quantity_milli=v_current_qty+v_delta_qty,updated_at=now()::text
        where branch_id=v_sale.branch_id and product_id=v_product_id;
      if not found then
        insert into public.inventory(branch_id,product_id,quantity_milli,updated_at)
        values(v_sale.branch_id,v_product_id,v_current_qty+v_delta_qty,now()::text);
      end if;
      insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
      values(gen_random_uuid()::text,v_sale.branch_id,v_product_id,'adjustment',v_delta_qty,p_sale_id,
        'تصحيح مخزون بسبب تعديل الفاتورة '||v_sale.invoice_number,p_user_id);
    end if;
  end loop;

  v_delta_cash:=v_new_total-v_sale.total_minor;
  if v_delta_cash<>0 then
    perform pg_advisory_xact_lock(hashtext(v_sale.branch_id||':accessory'));
    select coalesce(sum(case
      when movement_type in ('sale_income','deposit','opening_balance') then amount_minor
      when movement_type in ('withdrawal','expense','refund') then -amount_minor
      else 0 end),0)
    into v_drawer_balance from public.cash_movements
    where branch_id=v_sale.branch_id and drawer_key='accessory';
    if v_delta_cash<0 and -v_delta_cash>v_drawer_balance then
      raise exception 'رصيد درج الإكسسوارات لا يكفي لعكس فرق الفاتورة';
    end if;
    insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
    values(gen_random_uuid()::text,v_sale.branch_id,
      case when v_delta_cash>0 then 'sale_income' else 'refund' end,
      abs(v_delta_cash),'فرق تعديل الفاتورة '||v_sale.invoice_number,p_sale_id,p_user_id,'accessory');
  end if;

  delete from public.sale_items where sale_id=p_sale_id;
  for v_item in select value from jsonb_array_elements(v_new_items) loop
    select * into v_product from public.products where id=v_item->>'product_id';
    insert into public.sale_items(id,sale_id,product_id,product_name_snapshot,quantity_milli,
      unit_price_minor,discount_minor,line_total_minor,unit_cost_minor)
    values(gen_random_uuid()::text,p_sale_id,v_product.id,v_product.name,
      (v_item->>'quantity_milli')::bigint,(v_item->>'unit_price_minor')::bigint,0,
      (v_item->>'line_total_minor')::bigint,coalesce((v_item->>'unit_cost_minor')::bigint,0));
  end loop;

  update public.sales set
    subtotal_minor=v_subtotal,total_minor=v_new_total,paid_minor=v_new_total,
    customer_name=nullif(trim(coalesce(p_customer_name,'')),''),
    note=nullif(trim(coalesce(p_note,'')),'')
  where id=p_sale_id;

  insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
  values(gen_random_uuid()::text,v_sale.branch_id,p_user_id,'update','sale',p_sale_id,
    jsonb_build_object('invoice_number',v_sale.invoice_number,'before',jsonb_build_object(
      'customer_name',v_sale.customer_name,'note',v_sale.note,'subtotal_minor',v_sale.subtotal_minor,
      'discount_minor',v_sale.discount_minor,'total_minor',v_sale.total_minor,'items',v_old_items
    ),'after',jsonb_build_object('customer_name',p_customer_name,'note',p_note,
      'subtotal_minor',v_subtotal,'discount_minor',v_sale.discount_minor,
      'total_minor',v_new_total,'items',v_new_items))::text);

  return jsonb_build_object('ok',true,'sale_id',p_sale_id,'subtotal_minor',v_subtotal,
    'total_minor',v_new_total,'cash_difference_minor',v_delta_cash);
end;
$function$
;
create or replace function public.smsm_update_sale_invoice(p_user_id text,p_sale_id text,p_customer_name text,p_note text,p_items jsonb)
returns jsonb language sql security invoker set search_path=''
as $$ select private.smsm_update_sale_invoice(p_user_id,p_sale_id,p_customer_name,p_note,p_items); $$;
revoke all on function private.smsm_update_sale_invoice(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function private.smsm_update_sale_invoice(text,text,text,text,jsonb) to service_role;
revoke all on function public.smsm_update_sale_invoice(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.smsm_update_sale_invoice(text,text,text,text,jsonb) to service_role;