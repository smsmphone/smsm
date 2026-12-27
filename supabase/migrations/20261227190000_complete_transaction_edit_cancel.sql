-- Complete audited edit/cancel implementation.
alter table public.sale_returns add column if not exists cancelled_at text;
alter table public.sale_returns add column if not exists cancelled_by text references public.users(id);
alter table public.financial_transactions add column if not exists cancelled_at text;
alter table public.financial_transactions add column if not exists cancelled_by text references public.users(id);
alter table public.cash_movements add column if not exists cancelled_at text;
alter table public.cash_movements add column if not exists cancelled_by text references public.users(id);

CREATE OR REPLACE FUNCTION private.smsm_update_drawer_movement(p_user_id text, p_movement_id text, p_drawer_key text, p_movement_type text, p_amount_minor bigint, p_description text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare v_user public.users%rowtype; v_movement public.cash_movements%rowtype; v_old_balance bigint; v_new_balance bigint; v_effect bigint;
begin
 select * into v_user from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into v_movement from public.cash_movements where id=p_movement_id for update;
 if not found then raise exception 'الحركة غير موجودة'; end if;
 if v_movement.cancelled_at is not null then raise exception 'لا يمكن تعديل حركة ملغاة'; end if;
 if v_user.role='employee' and v_user.branch_id is distinct from v_movement.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if not exists(select 1 from public.branches where id=v_movement.branch_id and is_active=1) then raise exception 'الفرع غير نشط'; end if;
 if v_movement.movement_type not in ('deposit','withdrawal') then raise exception 'يمكن تعديل حركات السحب والإيداع فقط؛ حركات البيع والمرتجع لها تعديل مستقل'; end if;
 if p_drawer_key not in ('basic','accessory','transaction_profit','maintenance') then raise exception 'الدرج غير صحيح'; end if;
 if p_movement_type not in ('deposit','withdrawal') or p_amount_minor is null or p_amount_minor<=0 or p_amount_minor>100000000000 then raise exception 'المبلغ أو نوع الحركة غير صحيح'; end if;
 if coalesce(length(trim(p_description)),0)>180 then raise exception 'الوصف طويل'; end if;
 perform pg_advisory_xact_lock(hashtext(v_movement.branch_id||':'||least(v_movement.drawer_key,p_drawer_key)));
 perform pg_advisory_xact_lock(hashtext(v_movement.branch_id||':'||greatest(v_movement.drawer_key,p_drawer_key)));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into v_old_balance from public.cash_movements where branch_id=v_movement.branch_id and drawer_key=v_movement.drawer_key and id<>p_movement_id;
 if p_drawer_key<>v_movement.drawer_key and v_old_balance<0 then raise exception 'لا يمكن نقل الحركة لأن ذلك سيجعل رصيد الدرج الأصلي سالبًا'; end if;
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into v_new_balance from public.cash_movements where branch_id=v_movement.branch_id and drawer_key=p_drawer_key and id<>p_movement_id;
 v_effect:=case when p_movement_type='deposit' then p_amount_minor else -p_amount_minor end;
 if v_new_balance+v_effect<0 then raise exception 'المبلغ أكبر من رصيد الدرج الحالي'; end if;
 update public.cash_movements set drawer_key=p_drawer_key,movement_type=p_movement_type,amount_minor=p_amount_minor,description=coalesce(nullif(trim(p_description),''),'حركة درج') where id=p_movement_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,v_movement.branch_id,p_user_id,'update','drawer_movement',p_movement_id,
 jsonb_build_object('before',jsonb_build_object('drawer_key',v_movement.drawer_key,'movement_type',v_movement.movement_type,'amount_minor',v_movement.amount_minor,'description',v_movement.description),
 'after',jsonb_build_object('drawer_key',p_drawer_key,'movement_type',p_movement_type,'amount_minor',p_amount_minor,'description',p_description),
 'balance_before_minor',v_new_balance,'balance_after_minor',v_new_balance+v_effect)::text);
 return jsonb_build_object('ok',true,'movement_id',p_movement_id,'drawer_key',p_drawer_key,'balance_after_minor',v_new_balance+v_effect);
end;$function$
;

CREATE OR REPLACE FUNCTION private.smsm_update_financial_transaction(p_user_id text, p_transaction_id text, p_transaction_type text, p_amount_minor bigint, p_commission_minor bigint, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user public.users%rowtype;
  v_tx public.financial_transactions%rowtype;
  v_balance_profit bigint;
  v_new_profit bigint;
BEGIN
  SELECT * INTO v_user FROM public.users WHERE id=p_user_id AND is_active=1;
  IF NOT FOUND THEN RAISE EXCEPTION 'الحساب غير نشط'; END IF;

  SELECT * INTO v_tx FROM public.financial_transactions WHERE id=p_transaction_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'المعاملة غير موجودة'; END IF;
  IF v_tx.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'لا يمكن تعديل معاملة ملغاة'; END IF;
  IF v_user.role='employee' AND v_user.branch_id IS DISTINCT FROM v_tx.branch_id THEN RAISE EXCEPTION 'غير مسموح خارج فرعك'; END IF;
  IF p_transaction_type NOT IN ('withdrawal','deposit') OR p_amount_minor IS NULL OR p_amount_minor<=0
     OR p_commission_minor IS NULL OR p_commission_minor<0 THEN
    RAISE EXCEPTION 'بيانات المعاملة غير صحيحة';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext(v_tx.branch_id || ':transaction_profit'));

  SELECT coalesce(sum(
    CASE
      WHEN movement_type IN ('sale_income','deposit','opening_balance') THEN amount_minor
      WHEN movement_type IN ('withdrawal','expense','refund') THEN -amount_minor
      ELSE 0
    END
  ),0)
  INTO v_balance_profit
  FROM public.cash_movements
  WHERE branch_id=v_tx.branch_id AND drawer_key='transaction_profit';

  v_new_profit := v_balance_profit - v_tx.commission_minor + p_commission_minor;
  IF v_new_profit < 0 THEN RAISE EXCEPTION 'التعديل سيجعل رصيد أرباح المعاملات سالبًا'; END IF;

  IF v_tx.commission_minor > 0 THEN
    INSERT INTO public.cash_movements
      (id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
    VALUES
      (gen_random_uuid()::text,v_tx.branch_id,'withdrawal',v_tx.commission_minor,
       'عكس عمولة سابقة بسبب تعديل المعاملة '||p_transaction_id,
       p_transaction_id,p_user_id,'transaction_profit');
  END IF;

  IF p_commission_minor > 0 THEN
    INSERT INTO public.cash_movements
      (id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
    VALUES
      (gen_random_uuid()::text,v_tx.branch_id,'deposit',p_commission_minor,
       'عمولة بعد تعديل المعاملة '||p_transaction_id,
       p_transaction_id,p_user_id,'transaction_profit');
  END IF;

  UPDATE public.financial_transactions
  SET transaction_type=p_transaction_type,
      amount_minor=p_amount_minor,
      commission_minor=p_commission_minor,
      note=nullif(trim(coalesce(p_note,'')),'')
  WHERE id=p_transaction_id;

  INSERT INTO public.audit_log
    (id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
  VALUES
    (gen_random_uuid()::text,v_tx.branch_id,p_user_id,'update','financial_transaction',p_transaction_id,
     jsonb_build_object(
       'before',jsonb_build_object('transaction_type',v_tx.transaction_type,'amount_minor',v_tx.amount_minor,
                                  'commission_minor',v_tx.commission_minor,'note',v_tx.note),
       'after',jsonb_build_object('transaction_type',p_transaction_type,'amount_minor',p_amount_minor,
                                 'commission_minor',p_commission_minor,'note',p_note),
       'drawer_effect','commission_only_transaction_profit'
     )::text);

  RETURN jsonb_build_object('ok',true,'transaction_id',p_transaction_id);
END;
$function$
;

CREATE OR REPLACE FUNCTION private.smsm_update_sale_invoice(p_user_id text, p_sale_id text, p_customer_name text, p_note text, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
 v_user public.users%rowtype; v_sale public.sales%rowtype; v_product public.products%rowtype; v_item jsonb;
 v_product_id text; v_old_qty bigint; v_new_qty bigint; v_delta_qty bigint; v_current_qty bigint;
 v_subtotal bigint:=0; v_new_total bigint:=0; v_delta_cash bigint; v_drawer_balance bigint;
 v_qty bigint; v_price bigint; v_line_total bigint; v_old_items jsonb; v_new_items jsonb:='[]'::jsonb; v_returned bigint;
begin
 select * into v_user from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into v_sale from public.sales where id=p_sale_id for update;
 if not found then raise exception 'الفاتورة غير موجودة'; end if;
 if v_user.role='employee' and v_user.branch_id is distinct from v_sale.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if v_user.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if v_sale.status not in ('completed','refunded') or v_sale.payment_method<>'cash' then raise exception 'لا يمكن تعديل فاتورة ملغاة أو غير نقدية'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>50 then raise exception 'الفاتورة يجب أن تحتوي من صنف إلى 50 صنفًا'; end if;
 if (select count(*) from jsonb_array_elements(p_items))<>(select count(distinct value->>'product_id') from jsonb_array_elements(p_items)) then raise exception 'لا تكرر المنتج نفسه في أكثر من سطر'; end if;
 if exists(select 1 from public.sale_items si where si.sale_id=p_sale_id and exists(select 1 from public.sale_return_items ri join public.sale_returns rr on rr.id=ri.return_id where ri.sale_item_id=si.id and rr.cancelled_at is null) and not exists(select 1 from jsonb_array_elements(p_items) v where v->>'product_id'=si.product_id)) then raise exception 'لا يمكن حذف صنف عليه مرتجع سابق؛ عدّل كميته أو ألغِ المرتجع أولًا'; end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'product_id',product_id,'product_name',product_name_snapshot,'quantity_milli',quantity_milli,'unit_price_minor',unit_price_minor,'discount_minor',discount_minor,'line_total_minor',line_total_minor) order by product_name_snapshot),'[]'::jsonb)
 into v_old_items from public.sale_items where sale_id=p_sale_id;
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_product_id:=nullif(trim(v_item->>'product_id'),''); v_qty:=(v_item->>'quantity_milli')::bigint; v_price:=(v_item->>'unit_price_minor')::bigint;
  if v_product_id is null or v_qty<=0 or v_qty>1000000000 or v_price<0 or v_price>100000000000 then raise exception 'راجع المنتج والكمية والسعر'; end if;
  select * into v_product from public.products where id=v_product_id and is_active=1;
  if not found then raise exception 'أحد المنتجات غير متاح'; end if;
  select coalesce(sum(ri.quantity_milli),0) into v_returned from public.sale_return_items ri join public.sale_returns rr on rr.id=ri.return_id where rr.sale_id=p_sale_id and rr.cancelled_at is null and ri.sale_item_id in (select id from public.sale_items where sale_id=p_sale_id and product_id=v_product_id);
  if v_qty<v_returned then raise exception 'لا يمكن تقليل كمية الصنف عن الكمية المرتجعة بالفعل'; end if;
  v_line_total:=round(v_qty::numeric*v_price::numeric/1000)::bigint; v_subtotal:=v_subtotal+v_line_total;
  v_new_items:=v_new_items||jsonb_build_array(jsonb_build_object('product_id',v_product.id,'product_name',v_product.name,'quantity_milli',v_qty,'unit_price_minor',v_price,'line_total_minor',v_line_total,'unit_cost_minor',coalesce((select si.unit_cost_minor from public.sale_items si where si.sale_id=p_sale_id and si.product_id=v_product.id limit 1),v_product.purchase_price_minor,0)));
 end loop;
 if v_sale.discount_minor>v_subtotal then raise exception 'الخصم الحالي أكبر من إجمالي الأصناف بعد التعديل'; end if;
 v_new_total:=v_subtotal-v_sale.discount_minor;
 for v_product_id in select product_id from public.sale_items where sale_id=p_sale_id union select value->>'product_id' from jsonb_array_elements(p_items) order by 1 loop
  select coalesce(sum(quantity_milli),0) into v_old_qty from public.sale_items where sale_id=p_sale_id and product_id=v_product_id;
  select coalesce(sum((value->>'quantity_milli')::bigint),0) into v_new_qty from jsonb_array_elements(p_items) where value->>'product_id'=v_product_id;
  v_delta_qty:=v_old_qty-v_new_qty;
  if v_delta_qty<>0 then
   perform pg_advisory_xact_lock(hashtext(v_sale.branch_id||':invoice-stock:'||v_product_id));
   select quantity_milli into v_current_qty from public.inventory where branch_id=v_sale.branch_id and product_id=v_product_id for update;
   if not found then v_current_qty:=0; end if;
   if v_current_qty+v_delta_qty<0 then raise exception 'المخزون غير كافٍ لإتمام تعديل أحد الأصناف'; end if;
   update public.inventory set quantity_milli=v_current_qty+v_delta_qty,updated_at=now()::text where branch_id=v_sale.branch_id and product_id=v_product_id;
   if not found then insert into public.inventory(branch_id,product_id,quantity_milli,updated_at) values(v_sale.branch_id,v_product_id,v_current_qty+v_delta_qty,now()::text); end if;
   insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by) values(gen_random_uuid()::text,v_sale.branch_id,v_product_id,'adjustment',v_delta_qty,p_sale_id,'تصحيح مخزون بسبب تعديل الفاتورة '||v_sale.invoice_number,p_user_id);
  end if;
 end loop;
 v_delta_cash:=v_new_total-v_sale.total_minor;
 if v_delta_cash<>0 then
  perform pg_advisory_xact_lock(hashtext(v_sale.branch_id||':accessory'));
  select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0) into v_drawer_balance from public.cash_movements where branch_id=v_sale.branch_id and drawer_key='accessory';
  if v_delta_cash<0 and -v_delta_cash>v_drawer_balance then raise exception 'رصيد درج الإكسسوارات لا يكفي لعكس فرق الفاتورة'; end if;
  insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
  values(gen_random_uuid()::text,v_sale.branch_id,case when v_delta_cash>0 then 'sale_income' else 'refund' end,abs(v_delta_cash),'فرق تعديل الفاتورة '||v_sale.invoice_number,p_sale_id,p_user_id,'accessory');
 end if;
 for v_item in select value from jsonb_array_elements(v_new_items) loop
  update public.sale_items set product_name_snapshot=v_item->>'product_name',quantity_milli=(v_item->>'quantity_milli')::bigint,unit_price_minor=(v_item->>'unit_price_minor')::bigint,discount_minor=0,line_total_minor=(v_item->>'line_total_minor')::bigint,unit_cost_minor=coalesce((v_item->>'unit_cost_minor')::bigint,0)
   where sale_id=p_sale_id and product_id=v_item->>'product_id';
  if not found then
   insert into public.sale_items(id,sale_id,product_id,product_name_snapshot,quantity_milli,unit_price_minor,discount_minor,line_total_minor,unit_cost_minor)
   values(gen_random_uuid()::text,p_sale_id,v_item->>'product_id',v_item->>'product_name',(v_item->>'quantity_milli')::bigint,(v_item->>'unit_price_minor')::bigint,0,(v_item->>'line_total_minor')::bigint,coalesce((v_item->>'unit_cost_minor')::bigint,0));
  end if;
 end loop;
 delete from public.sale_items si where si.sale_id=p_sale_id and not exists(select 1 from jsonb_array_elements(p_items) v where v->>'product_id'=si.product_id);
 update public.sales set subtotal_minor=v_subtotal,total_minor=v_new_total,paid_minor=v_new_total,customer_name=nullif(trim(coalesce(p_customer_name,'')),''),note=nullif(trim(coalesce(p_note,'')),''),
  status=case when exists(select 1 from public.sale_items si where si.sale_id=p_sale_id and si.quantity_milli>coalesce((select sum(ri.quantity_milli) from public.sale_return_items ri join public.sale_returns rr on rr.id=ri.return_id where ri.sale_item_id=si.id and rr.cancelled_at is null),0)) then 'completed' else 'refunded' end
 where id=p_sale_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,v_sale.branch_id,p_user_id,'update','sale',p_sale_id,jsonb_build_object('invoice_number',v_sale.invoice_number,'before',jsonb_build_object('customer_name',v_sale.customer_name,'note',v_sale.note,'subtotal_minor',v_sale.subtotal_minor,'discount_minor',v_sale.discount_minor,'total_minor',v_sale.total_minor,'items',v_old_items),'after',jsonb_build_object('customer_name',p_customer_name,'note',p_note,'subtotal_minor',v_subtotal,'discount_minor',v_sale.discount_minor,'total_minor',v_new_total,'items',v_new_items),'active_returns_preserved',true)::text);
 return jsonb_build_object('ok',true,'sale_id',p_sale_id,'subtotal_minor',v_subtotal,'total_minor',v_new_total,'cash_difference_minor',v_delta_cash);
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_cancel_sale_invoice(p_user_id text, p_sale_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; s public.sales%rowtype; r record; bal bigint;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into s from public.sales where id=p_sale_id for update;
 if not found then raise exception 'الفاتورة غير موجودة'; end if;
 if u.role='employee' and u.branch_id is distinct from s.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if s.status='voided' then raise exception 'الفاتورة ملغاة بالفعل'; end if;
 if s.status not in ('completed','refunded') then raise exception 'حالة الفاتورة لا تسمح بالإلغاء'; end if;
 if exists(select 1 from public.sale_returns where sale_id=p_sale_id and cancelled_at is null) then
  raise exception 'ألغِ المرتجعات المرتبطة أولًا قبل إلغاء فاتورة البيع';
 end if;
 perform pg_advisory_xact_lock(hashtext(s.branch_id||':accessory'));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=s.branch_id and drawer_key='accessory';
 if bal<s.total_minor then raise exception 'رصيد درج الإكسسوارات لا يكفي لعكس قيمة الفاتورة؛ راجع الحركات أولًا'; end if;
 for r in select product_id,sum(quantity_milli)::bigint qty from public.sale_items where sale_id=p_sale_id group by product_id loop
  insert into public.inventory(branch_id,product_id,quantity_milli,updated_at) values(s.branch_id,r.product_id,r.qty,now()::text)
  on conflict(branch_id,product_id) do update set quantity_milli=public.inventory.quantity_milli+excluded.quantity_milli,updated_at=excluded.updated_at;
  insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
  values(gen_random_uuid()::text,s.branch_id,r.product_id,'adjustment',r.qty,p_sale_id,'عكس مخزون فاتورة ملغاة '||s.invoice_number,p_user_id);
 end loop;
 insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
 values(gen_random_uuid()::text,s.branch_id,'withdrawal',s.total_minor,'إلغاء فاتورة بيع '||s.invoice_number,p_sale_id,p_user_id,'accessory');
 update public.sales set status='voided' where id=p_sale_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,s.branch_id,p_user_id,'cancel','sale',p_sale_id,jsonb_build_object('invoice_number',s.invoice_number,'total_minor',s.total_minor,'stock_reversed',true,'drawer_effect','accessory_withdrawal')::text);
 return jsonb_build_object('ok',true,'sale_id',p_sale_id,'status','voided');
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_cancel_sale_return(p_user_id text, p_return_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; r public.sale_returns%rowtype; it record; bal bigint; remaining boolean;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into r from public.sale_returns where id=p_return_id for update;
 if not found then raise exception 'فاتورة المرتجع غير موجودة'; end if;
 if u.role='employee' and u.branch_id is distinct from r.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if r.cancelled_at is not null then raise exception 'فاتورة المرتجع ملغاة بالفعل'; end if;
 perform pg_advisory_xact_lock(hashtext(r.branch_id||':accessory'));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=r.branch_id and drawer_key='accessory';
 for it in select product_id,sum(quantity_milli)::bigint qty from public.sale_return_items where return_id=p_return_id group by product_id loop
  perform pg_advisory_xact_lock(hashtext(r.branch_id||':return-stock:'||it.product_id));
  update public.inventory set quantity_milli=quantity_milli-it.qty,updated_at=now()::text
   where branch_id=r.branch_id and product_id=it.product_id and quantity_milli>=it.qty;
  if not found then raise exception 'لا يمكن إلغاء المرتجع لأن الكمية المرتجعة لم تعد متوفرة بالمخزون'; end if;
  insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
  values(gen_random_uuid()::text,r.branch_id,it.product_id,'adjustment',-it.qty,p_return_id,'عكس مخزون مرتجع ملغى '||r.invoice_number,p_user_id);
 end loop;
 insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
 values(gen_random_uuid()::text,r.branch_id,'deposit',r.total_minor,'عكس صرف مرتجع ملغى '||r.invoice_number,p_return_id,p_user_id,'accessory');
 if r.sale_id is not null then update public.sale_return_items set sale_item_id=null where return_id=p_return_id; end if;
 update public.sale_returns set cancelled_at=now()::text,cancelled_by=p_user_id where id=p_return_id;
 if r.sale_id is not null then
  select exists(
   select 1 from public.sale_items si where si.sale_id=r.sale_id and si.quantity_milli>
    coalesce((select sum(ri.quantity_milli) from public.sale_return_items ri join public.sale_returns rr on rr.id=ri.return_id where ri.sale_item_id=si.id and rr.cancelled_at is null),0)
  ) into remaining;
  update public.sales set status=case when remaining then 'completed' else 'refunded' end where id=r.sale_id and status<>'voided';
 end if;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,r.branch_id,p_user_id,'cancel','sale_return',p_return_id,jsonb_build_object('invoice_number',r.invoice_number,'total_minor',r.total_minor,'sale_id',r.sale_id,'drawer_effect','accessory_deposit')::text);
 return jsonb_build_object('ok',true,'return_id',p_return_id,'cancelled',true);
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_cancel_financial_transaction(p_user_id text, p_transaction_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; t public.financial_transactions%rowtype; bal bigint;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into t from public.financial_transactions where id=p_transaction_id for update;
 if not found then raise exception 'المعاملة غير موجودة'; end if;
 if u.role='employee' and u.branch_id is distinct from t.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if t.cancelled_at is not null then raise exception 'المعاملة ملغاة بالفعل'; end if;
 perform pg_advisory_xact_lock(hashtext(t.branch_id||':transaction_profit'));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=t.branch_id and drawer_key='transaction_profit';
 if bal<t.commission_minor then raise exception 'رصيد أرباح المعاملات لا يكفي لعكس العمولة؛ راجع الحركات أولًا'; end if;
 if t.commission_minor>0 then
  insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
  values(gen_random_uuid()::text,t.branch_id,'withdrawal',t.commission_minor,'عكس عمولة معاملة ملغاة '||p_transaction_id,p_transaction_id,p_user_id,'transaction_profit');
 end if;
 update public.financial_transactions set cancelled_at=now()::text,cancelled_by=p_user_id where id=p_transaction_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,t.branch_id,p_user_id,'cancel','financial_transaction',p_transaction_id,jsonb_build_object('transaction_type',t.transaction_type,'amount_minor',t.amount_minor,'commission_minor',t.commission_minor,'drawer_effect','commission_only_reversed')::text);
 return jsonb_build_object('ok',true,'transaction_id',p_transaction_id,'cancelled',true);
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_update_independent_return(p_user_id text, p_return_id text, p_items jsonb, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; r public.sale_returns%rowtype; it jsonb; p public.products%rowtype; oldj jsonb; newj jsonb:='[]'::jsonb; pid text; oldq bigint; newq bigint; delta bigint; curq bigint; price bigint; qty bigint; amount bigint; newtotal bigint:=0; oldtotal bigint; cashdelta bigint; bal bigint;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into r from public.sale_returns where id=p_return_id for update;
 if not found or r.sale_id is not null then raise exception 'هذه ليست فاتورة مرتجع مستقلة'; end if;
 if u.role='employee' and u.branch_id is distinct from r.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if r.cancelled_at is not null then raise exception 'لا يمكن تعديل مرتجع ملغى'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>50 then raise exception 'أضف صنفًا واحدًا على الأقل'; end if;
 if (select count(*) from jsonb_array_elements(p_items))<>(select count(distinct value->>'product_id') from jsonb_array_elements(p_items)) then raise exception 'لا تكرر المنتج نفسه'; end if;
 select coalesce(jsonb_agg(jsonb_build_object('product_id',product_id,'product_name',product_name_snapshot,'quantity_milli',quantity_milli,'unit_price_minor',unit_price_minor) order by product_name_snapshot),'[]'::jsonb)
 into oldj from public.sale_return_items where return_id=p_return_id;
 oldtotal:=r.total_minor;
 for it in select value from jsonb_array_elements(p_items) loop
  pid:=nullif(trim(it->>'product_id'),''); qty:=(it->>'quantity_milli')::bigint; price:=(it->>'unit_price_minor')::bigint;
  if pid is null or qty<=0 or qty>1000000000 or price<=0 or price>100000000000 then raise exception 'راجع المنتج والكمية والسعر'; end if;
  select * into p from public.products where id=pid and is_active=1;
  if not found then raise exception 'أحد المنتجات غير متاح'; end if;
  amount:=round(qty::numeric*price::numeric/1000)::bigint;
  if amount<=0 then raise exception 'قيمة الصنف غير صحيحة'; end if;
  newtotal:=newtotal+amount;
  newj:=newj||jsonb_build_array(jsonb_build_object('product_id',pid,'product_name',p.name,'quantity_milli',qty,'unit_price_minor',price,'amount_minor',amount));
 end loop;
 perform pg_advisory_xact_lock(hashtext(r.branch_id||':accessory'));
 cashdelta:=newtotal-oldtotal;
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=r.branch_id and drawer_key='accessory';
 if cashdelta>bal then raise exception 'رصيد درج الإكسسوارات لا يكفي لزيادة قيمة المرتجع'; end if;
 for pid in
  select product_id from public.sale_return_items where return_id=p_return_id
  union select value->>'product_id' from jsonb_array_elements(p_items) order by 1
 loop
  select coalesce(sum(quantity_milli),0) into oldq from public.sale_return_items where return_id=p_return_id and product_id=pid;
  select coalesce(sum((value->>'quantity_milli')::bigint),0) into newq from jsonb_array_elements(p_items) where value->>'product_id'=pid;
  delta:=newq-oldq;
  if delta<>0 then
   perform pg_advisory_xact_lock(hashtext(r.branch_id||':return-stock:'||pid));
   select quantity_milli into curq from public.inventory where branch_id=r.branch_id and product_id=pid for update;
   if not found then curq:=0; end if;
   if curq+delta<0 then raise exception 'المخزون لا يكفي لتقليل كمية المرتجع'; end if;
   insert into public.inventory(branch_id,product_id,quantity_milli,updated_at) values(r.branch_id,pid,curq+delta,now()::text)
   on conflict(branch_id,product_id) do update set quantity_milli=excluded.quantity_milli,updated_at=excluded.updated_at;
   insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
   values(gen_random_uuid()::text,r.branch_id,pid,'adjustment',delta,p_return_id,'تعديل أصناف فاتورة المرتجع '||r.invoice_number,p_user_id);
  end if;
 end loop;
 delete from public.sale_return_items where return_id=p_return_id;
 for it in select value from jsonb_array_elements(newj) loop
  insert into public.sale_return_items(id,return_id,sale_item_id,product_id,quantity_milli,amount_minor,product_name_snapshot,unit_price_minor)
  values(gen_random_uuid()::text,p_return_id,null,it->>'product_id',(it->>'quantity_milli')::bigint,(it->>'amount_minor')::bigint,it->>'product_name',(it->>'unit_price_minor')::bigint);
 end loop;
 if cashdelta<>0 then
  insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
  values(gen_random_uuid()::text,r.branch_id,case when cashdelta>0 then 'refund' else 'deposit' end,abs(cashdelta),'فرق تعديل فاتورة المرتجع '||r.invoice_number,p_return_id,p_user_id,'accessory');
 end if;
 update public.sale_returns set total_minor=newtotal,note=nullif(trim(coalesce(p_note,'')),'') where id=p_return_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,r.branch_id,p_user_id,'update','independent_return',p_return_id,jsonb_build_object('invoice_number',r.invoice_number,'before',jsonb_build_object('total_minor',oldtotal,'items',oldj),'after',jsonb_build_object('total_minor',newtotal,'items',newj),'drawer_effect','accessory_only')::text);
 return jsonb_build_object('ok',true,'return_id',p_return_id,'total_minor',newtotal);
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_update_linked_return(p_user_id text, p_return_id text, p_items jsonb, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; r public.sale_returns%rowtype; s public.sales%rowtype; it jsonb; v_sale_item public.sale_items%rowtype;
 oldj jsonb; newj jsonb:='[]'::jsonb; oldtotal bigint; newtotal bigint:=0; qty bigint; amount bigint; pid text; oldq bigint; newq bigint; delta bigint; curq bigint; bal bigint; price bigint; remaining boolean;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into r from public.sale_returns where id=p_return_id for update;
 if not found or r.sale_id is null then raise exception 'هذه ليست فاتورة مرتجع مرتبطة بفاتورة بيع'; end if;
 if u.role='employee' and u.branch_id is distinct from r.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if r.cancelled_at is not null then raise exception 'لا يمكن تعديل مرتجع ملغى'; end if;
 select * into s from public.sales where id=r.sale_id for update;
 if not found or s.status='voided' then raise exception 'فاتورة البيع غير متاحة'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>50 then raise exception 'حدد صنفًا واحدًا على الأقل'; end if;
 if (select count(*) from jsonb_array_elements(p_items))<>(select count(distinct value->>'sale_item_id') from jsonb_array_elements(p_items)) then raise exception 'لا تكرر الصنف نفسه'; end if;
 select coalesce(jsonb_agg(jsonb_build_object('sale_item_id',sale_item_id,'product_id',product_id,'product_name',product_name_snapshot,'quantity_milli',quantity_milli,'unit_price_minor',unit_price_minor,'amount_minor',amount_minor) order by product_name_snapshot),'[]'::jsonb)
 into oldj from public.sale_return_items where return_id=p_return_id;
 oldtotal:=r.total_minor;
 for it in select value from jsonb_array_elements(p_items) loop
  qty:=(it->>'quantity_milli')::bigint;
  select * into v_sale_item from public.sale_items where id=it->>'sale_item_id' and sale_id=r.sale_id;
  if not found or qty<=0 or qty>1000000000 then raise exception 'الصنف أو الكمية غير صحيحة'; end if;
  select coalesce(sum(ri.quantity_milli),0) into oldq from public.sale_return_items ri join public.sale_returns rr on rr.id=ri.return_id
   where ri.sale_item_id=v_sale_item.id and rr.cancelled_at is null and ri.return_id<>p_return_id;
  if oldq+qty>v_sale_item.quantity_milli then raise exception 'الكمية أكبر من المتبقي القابل للمرتجع'; end if;
  price:=coalesce((select sri.unit_price_minor from public.sale_return_items sri where sri.return_id=p_return_id and sri.sale_item_id=v_sale_item.id),v_sale_item.unit_price_minor); amount:=round(qty::numeric*price::numeric/1000)::bigint;
  if amount<=0 then raise exception 'قيمة المرتجع غير صحيحة'; end if;
  newtotal:=newtotal+amount;
  newj:=newj||jsonb_build_array(jsonb_build_object('sale_item_id',v_sale_item.id,'product_id',v_sale_item.product_id,'product_name',v_sale_item.product_name_snapshot,'quantity_milli',qty,'unit_price_minor',price,'amount_minor',amount));
 end loop;
 perform pg_advisory_xact_lock(hashtext(r.branch_id||':accessory'));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=r.branch_id and drawer_key='accessory';
 if newtotal-oldtotal>bal then raise exception 'رصيد درج الإكسسوارات لا يكفي لزيادة المرتجع'; end if;
 for pid in select product_id from public.sale_return_items where return_id=p_return_id union select value->>'product_id' from jsonb_array_elements(newj) order by 1 loop
  select coalesce(sum(quantity_milli),0) into oldq from public.sale_return_items where return_id=p_return_id and product_id=pid;
  select coalesce(sum((value->>'quantity_milli')::bigint),0) into newq from jsonb_array_elements(newj) where value->>'product_id'=pid;
  delta:=newq-oldq;
  if delta<>0 then
   perform pg_advisory_xact_lock(hashtext(r.branch_id||':return-stock:'||pid));
   select quantity_milli into curq from public.inventory where branch_id=r.branch_id and product_id=pid for update;
   if not found then curq:=0; end if;
   if curq+delta<0 then raise exception 'المخزون لا يكفي لتقليل كمية المرتجع'; end if;
   insert into public.inventory(branch_id,product_id,quantity_milli,updated_at) values(r.branch_id,pid,curq+delta,now()::text)
   on conflict(branch_id,product_id) do update set quantity_milli=excluded.quantity_milli,updated_at=excluded.updated_at;
   insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,reference_id,note,created_by)
   values(gen_random_uuid()::text,r.branch_id,pid,'adjustment',delta,p_return_id,'تعديل أصناف مرتجع الفاتورة '||r.invoice_number,p_user_id);
  end if;
 end loop;
 delete from public.sale_return_items where return_id=p_return_id;
 for it in select value from jsonb_array_elements(newj) loop
  insert into public.sale_return_items(id,return_id,sale_item_id,product_id,quantity_milli,amount_minor,product_name_snapshot,unit_price_minor)
  values(gen_random_uuid()::text,p_return_id,it->>'sale_item_id',it->>'product_id',(it->>'quantity_milli')::bigint,(it->>'amount_minor')::bigint,it->>'product_name',(it->>'unit_price_minor')::bigint);
 end loop;
 if newtotal<>oldtotal then
  insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
  values(gen_random_uuid()::text,r.branch_id,case when newtotal>oldtotal then 'refund' else 'deposit' end,abs(newtotal-oldtotal),'فرق تعديل مرتجع الفاتورة '||r.invoice_number,p_return_id,p_user_id,'accessory');
 end if;
 update public.sale_returns set total_minor=newtotal,note=nullif(trim(coalesce(p_note,'')),'') where id=p_return_id;
 select exists(select 1 from public.sale_items si where si.sale_id=r.sale_id and si.quantity_milli>coalesce((select sum(ri.quantity_milli) from public.sale_return_items ri join public.sale_returns rr on rr.id=ri.return_id where ri.sale_item_id=si.id and rr.cancelled_at is null),0)) into remaining;
 update public.sales set status=case when remaining then 'completed' else 'refunded' end where id=r.sale_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,r.branch_id,p_user_id,'update','sale_return',p_return_id,jsonb_build_object('invoice_number',r.invoice_number,'before',jsonb_build_object('total_minor',oldtotal,'items',oldj),'after',jsonb_build_object('total_minor',newtotal,'items',newj))::text);
 return jsonb_build_object('ok',true,'return_id',p_return_id,'total_minor',newtotal);
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_cancel_drawer_movement(p_user_id text, p_movement_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; m public.cash_movements%rowtype; creator public.users%rowtype; bal bigint; reverse_type text;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into m from public.cash_movements where id=p_movement_id for update;
 if not found then raise exception 'حركة الدرج غير موجودة'; end if;
 if u.role='employee' and u.branch_id is distinct from m.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if m.cancelled_at is not null then raise exception 'الحركة ملغاة بالفعل'; end if;
 if u.role='employee' and m.movement_type='withdrawal' and m.created_by is not null then
  select * into creator from public.users where id=m.created_by;
  if creator.role in ('owner','system_manager') then raise exception 'لا يمكن للموظف إلغاء سحب حسن الإداري'; end if;
 end if;
 if not ((m.movement_type in ('deposit','withdrawal')) or (m.drawer_key='maintenance' and m.movement_type='sale_income')) then
  raise exception 'هذه الحركة مرتبطة بفاتورة بيع أو مرتجع؛ ألغها من سجل الفواتير';
 end if;
 perform pg_advisory_xact_lock(hashtext(m.branch_id||':'||m.drawer_key));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=m.branch_id and drawer_key=m.drawer_key;
 reverse_type:=case when m.movement_type in ('deposit','sale_income','opening_balance') then 'withdrawal' else 'deposit' end;
 if reverse_type='withdrawal' and bal<m.amount_minor then raise exception 'رصيد الدرج لا يكفي لعكس هذه الحركة'; end if;
 insert into public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
 values(gen_random_uuid()::text,m.branch_id,reverse_type,m.amount_minor,'عكس حركة ملغاة: '||coalesce(m.description,m.id),m.id,p_user_id,m.drawer_key);
 update public.cash_movements set cancelled_at=now()::text,cancelled_by=p_user_id where id=p_movement_id;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,m.branch_id,p_user_id,'cancel','drawer_movement',p_movement_id,jsonb_build_object('drawer_key',m.drawer_key,'movement_type',m.movement_type,'amount_minor',m.amount_minor,'reverse_movement_type',reverse_type)::text);
 return jsonb_build_object('ok',true,'movement_id',p_movement_id,'cancelled',true);
end; $function$
;

CREATE OR REPLACE FUNCTION public.smsm_update_maintenance_movement(p_user_id text, p_movement_id text, p_amount_minor bigint, p_description text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare u public.users%rowtype; m public.cash_movements%rowtype; bal bigint; delta bigint;
begin
 select * into u from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 select * into m from public.cash_movements where id=p_movement_id for update;
 if not found or m.drawer_key<>'maintenance' or m.movement_type<>'sale_income' then raise exception 'عملية الصيانة غير موجودة'; end if;
 if m.cancelled_at is not null then raise exception 'لا يمكن تعديل عملية ملغاة'; end if;
 if u.role='employee' and u.branch_id is distinct from m.branch_id then raise exception 'غير مسموح خارج فرعك'; end if;
 if u.role not in ('owner','system_manager','employee') then raise exception 'غير مسموح'; end if;
 if p_amount_minor is null or p_amount_minor<=0 or p_amount_minor>100000000000 or nullif(trim(coalesce(p_description,'')),'') is null or length(p_description)>180 then raise exception 'راجع المبلغ واسم عملية الصيانة'; end if;
 perform pg_advisory_xact_lock(hashtext(m.branch_id||':maintenance'));
 select coalesce(sum(case when movement_type in ('sale_income','deposit','opening_balance') then amount_minor when movement_type in ('withdrawal','expense','refund') then -amount_minor else 0 end),0)
 into bal from public.cash_movements where branch_id=m.branch_id and drawer_key='maintenance';
 delta:=p_amount_minor-m.amount_minor;
 if delta<0 and -delta>bal then raise exception 'رصيد درج الصيانة غير كافٍ للتعديل'; end if;
 update public.cash_movements set amount_minor=p_amount_minor,description=trim(p_description) where id=p_movement_id;

 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
 values(gen_random_uuid()::text,m.branch_id,p_user_id,'update','maintenance',p_movement_id,jsonb_build_object('before',jsonb_build_object('amount_minor',m.amount_minor,'description',m.description),'after',jsonb_build_object('amount_minor',p_amount_minor,'description',p_description))::text);
 return jsonb_build_object('ok',true,'movement_id',p_movement_id);
end; $function$
;

revoke all on function public.smsm_cancel_sale_invoice(text,text) from public,anon,authenticated;
revoke all on function public.smsm_cancel_sale_return(text,text) from public,anon,authenticated;
revoke all on function public.smsm_cancel_financial_transaction(text,text) from public,anon,authenticated;
revoke all on function public.smsm_update_independent_return(text,text,jsonb,text) from public,anon,authenticated;
revoke all on function public.smsm_update_linked_return(text,text,jsonb,text) from public,anon,authenticated;
revoke all on function public.smsm_cancel_drawer_movement(text,text) from public,anon,authenticated;
revoke all on function public.smsm_update_maintenance_movement(text,text,bigint,text) from public,anon,authenticated;
grant execute on function public.smsm_cancel_sale_invoice(text,text) to service_role;
grant execute on function public.smsm_cancel_sale_return(text,text) to service_role;
grant execute on function public.smsm_cancel_financial_transaction(text,text) to service_role;
grant execute on function public.smsm_update_independent_return(text,text,jsonb,text) to service_role;
grant execute on function public.smsm_update_linked_return(text,text,jsonb,text) to service_role;
grant execute on function public.smsm_cancel_drawer_movement(text,text) to service_role;
grant execute on function public.smsm_update_maintenance_movement(text,text,bigint,text) to service_role;
