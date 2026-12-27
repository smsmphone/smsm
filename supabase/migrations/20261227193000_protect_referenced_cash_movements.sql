-- Prevent direct modification of accounting movements tied to invoices, returns or financial transactions.
do $$
declare d text; old text; n text;
begin
 select pg_get_functiondef('private.smsm_update_drawer_movement(text,text,text,text,bigint,text)'::regprocedure) into d;
 old:=' if v_movement.cancelled_at is not null then raise exception ''لا يمكن تعديل حركة ملغاة''; end if;';
 n:=old||chr(10)||' if v_movement.reference_id is not null then raise exception ''هذه الحركة مرتبطة بفاتورة أو معاملة؛ عدّلها من سجلها الأصلي''; end if;';
 if position(old in d)=0 then raise exception 'drawer reference guard anchor missing'; end if;
 d:=replace(d,old,n); execute d;
end $$;
do $$
declare d text; old text; n text;
begin
 select pg_get_functiondef('public.smsm_cancel_drawer_movement(text,text)'::regprocedure) into d;
 old:=' if m.cancelled_at is not null then raise exception ''الحركة ملغاة بالفعل''; end if;';
 n:=old||chr(10)||' if m.reference_id is not null then raise exception ''هذه الحركة مرتبطة بفاتورة أو معاملة؛ ألغها من سجلها الأصلي''; end if;';
 if position(old in d)=0 then raise exception 'cancel reference guard anchor missing'; end if;
 d:=replace(d,old,n); execute d;
end $$;
do $$
declare d text; old text; n text;
begin
 select pg_get_functiondef('public.smsm_update_maintenance_movement(text,text,bigint,text)'::regprocedure) into d;
 old:=' if m.cancelled_at is not null then raise exception ''لا يمكن تعديل عملية ملغاة''; end if;';
 n:=old||chr(10)||' if m.reference_id is not null then raise exception ''عملية الصيانة مرتبطة بسجل آخر ولا يمكن تعديلها من هنا''; end if;';
 if position(old in d)=0 then raise exception 'maintenance reference guard anchor missing'; end if;
 d:=replace(d,old,n); execute d;
end $$;