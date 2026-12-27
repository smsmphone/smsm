create or replace function public.smsm_update_product_and_stock(
 p_user_id text,p_product_id text,p_branch_id text,p_name text,p_price_minor bigint,p_quantity_milli bigint
) returns jsonb
language plpgsql
security invoker
set search_path=''
as $function$
declare
 v_user public.users%rowtype; v_product public.products%rowtype; v_old_qty bigint; v_delta bigint;
begin
 select * into v_user from public.users where id=p_user_id and is_active=1;
 if not found then raise exception 'الحساب غير نشط'; end if;
 if v_user.role not in ('owner','system_manager') then raise exception 'إدارة المنتجات والمخزون لحسن فقط'; end if;
 if not exists(select 1 from public.branches where id=p_branch_id and is_active=1) then raise exception 'الفرع غير نشط'; end if;
 if nullif(trim(coalesce(p_name,'')),'') is null or length(trim(p_name))>160 or p_price_minor is null or p_price_minor<0 or p_price_minor>100000000000 or mod(p_price_minor,100)<>0 or p_quantity_milli is null or p_quantity_milli<0 or p_quantity_milli>1000000000000 then raise exception 'راجع اسم المنتج والسعر والكمية'; end if;
 select * into v_product from public.products where id=p_product_id for update;
 if not found then raise exception 'المنتج غير موجود'; end if;
 perform pg_advisory_xact_lock(hashtext(p_branch_id||':product:'||p_product_id));
 select quantity_milli into v_old_qty from public.inventory where branch_id=p_branch_id and product_id=p_product_id for update;
 if not found then v_old_qty:=0; end if;
 v_delta:=p_quantity_milli-v_old_qty;
 update public.products set name=trim(p_name),default_price_minor=p_price_minor,updated_at=now()::text where id=p_product_id;
 if exists(select 1 from public.inventory where branch_id=p_branch_id and product_id=p_product_id) then update public.inventory set quantity_milli=p_quantity_milli,updated_at=now()::text where branch_id=p_branch_id and product_id=p_product_id;
 else insert into public.inventory(branch_id,product_id,quantity_milli,updated_at) values(p_branch_id,p_product_id,p_quantity_milli,now()::text); end if;
 if v_delta<>0 then insert into public.stock_movements(id,branch_id,product_id,movement_type,quantity_milli,note,created_by) values(gen_random_uuid()::text,p_branch_id,p_product_id,'adjustment',v_delta,'تعديل رصيد المخزون من شاشة المنتج',p_user_id); end if;
 insert into public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json) values(gen_random_uuid()::text,p_branch_id,p_user_id,'update','product',p_product_id,jsonb_build_object('before',jsonb_build_object('name',v_product.name,'default_price_minor',v_product.default_price_minor,'quantity_milli',v_old_qty),'after',jsonb_build_object('name',trim(p_name),'default_price_minor',p_price_minor,'quantity_milli',p_quantity_milli))::text);
 return jsonb_build_object('ok',true,'product_id',p_product_id,'quantity_delta_milli',v_delta);
end;
$function$;
revoke all on function public.smsm_update_product_and_stock(text,text,text,text,bigint,bigint) from public,anon,authenticated;
grant execute on function public.smsm_update_product_and_stock(text,text,text,text,bigint,bigint) to service_role;