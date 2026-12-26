CREATE OR REPLACE FUNCTION private.smsm_record_financial_transaction(
  p_user_id text, p_branch_id text, p_transaction_type text,
  p_amount_minor bigint, p_commission_minor bigint, p_note text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  v_user public.users%rowtype;
  v_id text := gen_random_uuid()::text;
BEGIN
  SELECT * INTO v_user FROM public.users WHERE id=p_user_id AND is_active=1;
  IF NOT FOUND THEN RAISE EXCEPTION 'الحساب غير نشط أو غير موجود'; END IF;
  IF p_transaction_type NOT IN ('withdrawal','deposit') THEN RAISE EXCEPTION 'نوع المعاملة غير صحيح'; END IF;
  IF p_amount_minor IS NULL OR p_amount_minor<=0 THEN RAISE EXCEPTION 'قيمة المعاملة يجب أن تكون أكبر من صفر'; END IF;
  IF p_commission_minor IS NULL OR p_commission_minor<0 THEN RAISE EXCEPTION 'العمولة غير صحيحة'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.branches WHERE id=p_branch_id AND is_active=1) THEN RAISE EXCEPTION 'الفرع غير موجود أو غير نشط'; END IF;
  IF v_user.role='employee' AND v_user.branch_id IS DISTINCT FROM p_branch_id THEN RAISE EXCEPTION 'غير مسموح بتسجيل معاملة خارج فرعك'; END IF;

  PERFORM pg_advisory_xact_lock(hashtext(p_branch_id||':transaction_profit'));
  INSERT INTO public.financial_transactions(id,branch_id,transaction_type,amount_minor,commission_minor,note,created_by)
  VALUES(v_id,p_branch_id,p_transaction_type,p_amount_minor,p_commission_minor,nullif(trim(coalesce(p_note,'')),''),p_user_id);

  IF p_commission_minor>0 THEN
    INSERT INTO public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
    VALUES(gen_random_uuid()::text,p_branch_id,'deposit',p_commission_minor,
      'عمولة '||CASE WHEN p_transaction_type='withdrawal' THEN 'سحب' ELSE 'إيداع' END,
      v_id,p_user_id,'transaction_profit');
  END IF;

  INSERT INTO public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
  VALUES(gen_random_uuid()::text,p_branch_id,p_user_id,'create','financial_transaction',v_id,
    jsonb_build_object('transaction_type',p_transaction_type,'amount_minor',p_amount_minor,
      'commission_minor',p_commission_minor,'note',p_note,
      'drawer_effect','commission_only_transaction_profit')::text);

  RETURN jsonb_build_object('ok',true,'transaction_id',v_id,'transaction_type',p_transaction_type,
    'amount_minor',p_amount_minor,'commission_minor',p_commission_minor);
END;
$function$;

CREATE OR REPLACE FUNCTION private.smsm_update_financial_transaction(
  p_user_id text, p_transaction_id text, p_transaction_type text,
  p_amount_minor bigint, p_commission_minor bigint, p_note text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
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
  IF v_user.role='employee' AND v_user.branch_id IS DISTINCT FROM v_tx.branch_id THEN RAISE EXCEPTION 'غير مسموح خارج فرعك'; END IF;
  IF p_transaction_type NOT IN ('withdrawal','deposit') OR p_amount_minor IS NULL OR p_amount_minor<=0
     OR p_commission_minor IS NULL OR p_commission_minor<0 THEN
    RAISE EXCEPTION 'بيانات المعاملة غير صحيحة';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext(v_tx.branch_id||':transaction_profit'));
  SELECT coalesce(sum(CASE
    WHEN movement_type IN ('sale_income','deposit','opening_balance') THEN amount_minor
    WHEN movement_type IN ('withdrawal','expense','refund') THEN -amount_minor
    ELSE 0 END),0)
  INTO v_balance_profit
  FROM public.cash_movements
  WHERE branch_id=v_tx.branch_id AND drawer_key='transaction_profit';

  v_new_profit:=v_balance_profit-v_tx.commission_minor+p_commission_minor;
  IF v_new_profit<0 THEN RAISE EXCEPTION 'التعديل سيجعل رصيد أرباح المعاملات سالبًا'; END IF;

  IF v_tx.commission_minor>0 THEN
    INSERT INTO public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
    VALUES(gen_random_uuid()::text,v_tx.branch_id,'withdrawal',v_tx.commission_minor,
      'عكس عمولة سابقة بسبب تعديل المعاملة '||p_transaction_id,p_transaction_id,p_user_id,'transaction_profit');
  END IF;
  IF p_commission_minor>0 THEN
    INSERT INTO public.cash_movements(id,branch_id,movement_type,amount_minor,description,reference_id,created_by,drawer_key)
    VALUES(gen_random_uuid()::text,v_tx.branch_id,'deposit',p_commission_minor,
      'عمولة بعد تعديل المعاملة '||p_transaction_id,p_transaction_id,p_user_id,'transaction_profit');
  END IF;

  UPDATE public.financial_transactions
  SET transaction_type=p_transaction_type,amount_minor=p_amount_minor,
      commission_minor=p_commission_minor,note=nullif(trim(coalesce(p_note,'')),'')
  WHERE id=p_transaction_id;

  INSERT INTO public.audit_log(id,branch_id,actor_user_id,action,entity_type,entity_id,details_json)
  VALUES(gen_random_uuid()::text,v_tx.branch_id,p_user_id,'update','financial_transaction',p_transaction_id,
    jsonb_build_object(
      'before',jsonb_build_object('transaction_type',v_tx.transaction_type,'amount_minor',v_tx.amount_minor,
        'commission_minor',v_tx.commission_minor,'note',v_tx.note),
      'after',jsonb_build_object('transaction_type',p_transaction_type,'amount_minor',p_amount_minor,
        'commission_minor',p_commission_minor,'note',p_note),
      'drawer_effect','commission_only_transaction_profit')::text);

  RETURN jsonb_build_object('ok',true,'transaction_id',p_transaction_id);
END;
$function$;
