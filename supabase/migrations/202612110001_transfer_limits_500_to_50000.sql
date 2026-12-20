-- 202612110001: Send Money limits corrected to N500 - N50,000 (5% fee on top, unchanged).
--
-- REVIEW ONLY. NOT applied to any database. Do not run on production until approved.
--
-- WHAT IT CHANGES: replaces ONE function, send_money_by_uid(uuid, text, bigint, text), with the same
--   signature and grants. Nothing else: no tables, columns, constraints, policies or data.
--   * limits: min N500 (50,000 kobo) / max N50,000 (5,000,000 kobo)  [replaces the earlier draft limits]
--   * below min  -> SQLSTATE SB405 'Minimum transfer amount is N500.'
--   * above max  -> SQLSTATE SB406 'Maximum transfer amount is N50,000.'
--   * balance < amount + 5% fee (checked again under the wallet row lock) -> SB402
--     'Insufficient balance. You need N5,250 to complete this transfer, including the 5% fee.'
--   * fee/idempotency/ledger/notification/platform-earnings logic is unchanged.
-- IMPACT ON EXISTING DATA: none. It does not read or modify past transfers, balances or ledger rows.
--   (Transfers that already exist are not re-validated; the new limits apply to new calls only.)
-- ORDER: run after 202612100003 (needs wallet_transfers/notifications). If 202612100003 has not been
--   applied yet, it already contains this same function, so this file is then a harmless no-op repeat.
-- ROLLBACK: re-create the function from the earlier draft of 202612100003 - not recommended.

BEGIN;

CREATE OR REPLACE FUNCTION public.send_money_by_uid(
  p_sender uuid,
  p_recipient_uid text,
  p_amount_kobo bigint,
  p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_min constant bigint := 50000;       -- N500
  c_max constant bigint := 5000000;     -- N50,000
  v_sender uuid := p_sender;
  v_recipient uuid;
  v_recipient_name text;
  v_sender_name text;
  v_existing public.wallet_transfers%ROWTYPE;
  v_ref text;
  v_balance bigint;
  v_fee bigint;
  v_total bigint;
  v_need_txt text;
BEGIN
  IF v_sender IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF p_idempotency_key IS NULL OR length(btrim(p_idempotency_key)) < 8 OR length(p_idempotency_key) > 100 THEN
    RAISE EXCEPTION 'A valid idempotency key is required' USING ERRCODE = '22023';
  END IF;
  IF p_amount_kobo IS NULL OR p_amount_kobo <= 0 OR p_amount_kobo % 100 <> 0 THEN
    RAISE EXCEPTION 'Invalid transfer amount' USING ERRCODE = '22023';
  END IF;
  IF p_amount_kobo < c_min THEN
    RAISE EXCEPTION 'Minimum transfer amount is ₦500.' USING ERRCODE = 'SB405';
  END IF;
  IF p_amount_kobo > c_max THEN
    RAISE EXCEPTION 'Maximum transfer amount is ₦50,000.' USING ERRCODE = 'SB406';
  END IF;

  -- Repeated request with the same key: return the original result, move nothing.
  SELECT * INTO v_existing FROM public.wallet_transfers
  WHERE sender_id = v_sender AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('success', true, 'duplicate', true,
      'reference', v_existing.reference, 'amountKobo', v_existing.amount_kobo,
      'feeKobo', v_existing.fee_kobo);
  END IF;

  SELECT id, username INTO v_recipient, v_recipient_name
  FROM public.profiles WHERE squadbet_uid = upper(btrim(p_recipient_uid));
  IF v_recipient IS NULL THEN
    RAISE EXCEPTION 'Recipient UID not found' USING ERRCODE = 'SB404';
  END IF;
  IF v_recipient = v_sender THEN
    RAISE EXCEPTION 'You cannot send money to yourself' USING ERRCODE = 'SB400';
  END IF;
  SELECT username INTO v_sender_name FROM public.profiles WHERE id = v_sender;

  INSERT INTO public.wallets (user_id) VALUES (v_sender), (v_recipient) ON CONFLICT (user_id) DO NOTHING;
  PERFORM 1 FROM public.wallets WHERE user_id IN (v_sender, v_recipient) ORDER BY user_id FOR UPDATE;

  -- A concurrent identical request may have finished while we waited for the lock.
  SELECT * INTO v_existing FROM public.wallet_transfers
  WHERE sender_id = v_sender AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('success', true, 'duplicate', true,
      'reference', v_existing.reference, 'amountKobo', v_existing.amount_kobo,
      'feeKobo', v_existing.fee_kobo);
  END IF;

  -- 5% of a whole-naira amount is always a whole number of kobo (amount is a multiple of 100).
  v_fee := (p_amount_kobo * 5) / 100;
  v_total := p_amount_kobo + v_fee;

  SELECT available_balance_kobo INTO v_balance FROM public.wallets WHERE user_id = v_sender;
  IF v_balance < v_total THEN
    v_need_txt := CASE WHEN v_total % 100 = 0
                       THEN to_char(v_total / 100, 'FM999,999,999')
                       ELSE to_char(v_total / 100.0, 'FM999,999,990.00') END;
    RAISE EXCEPTION 'Insufficient balance. You need ₦% to complete this transfer, including the 5%% fee.', v_need_txt
      USING ERRCODE = 'SB402';
  END IF;

  v_ref := 'TRF-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 16));

  UPDATE public.wallets SET available_balance_kobo = available_balance_kobo - v_total, updated_at = now()
  WHERE user_id = v_sender;
  UPDATE public.wallets SET available_balance_kobo = available_balance_kobo + p_amount_kobo, updated_at = now()
  WHERE user_id = v_recipient;

  INSERT INTO public.wallet_transfers (reference, sender_id, recipient_id, amount_kobo, fee_kobo, idempotency_key)
  VALUES (v_ref, v_sender, v_recipient, p_amount_kobo, v_fee, p_idempotency_key);

  INSERT INTO public.wallet_ledger (user_id, reference, entry_type, amount_kobo, description) VALUES
    (v_sender, 'transfer-out:' || v_ref, 'adjustment', p_amount_kobo,
     'Transfer sent to @' || v_recipient_name || ' (' || v_ref || ')'),
    (v_sender, 'transfer-fee:' || v_ref, 'adjustment', v_fee,
     '5% transfer fee for ' || v_ref),
    (v_recipient, 'transfer-in:' || v_ref, 'adjustment', p_amount_kobo,
     'Transfer received from @' || v_sender_name || ' (' || v_ref || ')');

  INSERT INTO public.platform_earnings (source_reference, amount_kobo, description)
  VALUES ('transfer-fee:' || v_ref, v_fee, '5% transfer fee from sender, transfer ' || v_ref);

  -- Last statement: reached only after the debit, credit and both ledger rows succeeded.
  INSERT INTO public.notifications (user_id, type, title, body, metadata)
  VALUES (v_recipient, 'money_received', 'Money Received!',
          'You''ve received ₦' || to_char(p_amount_kobo / 100, 'FM999,999,999') || ' from @' || v_sender_name || '.',
          jsonb_build_object('reference', v_ref, 'amount_kobo', p_amount_kobo,
                             'sender_username', v_sender_name, 'status', 'completed'));

  RETURN jsonb_build_object('success', true, 'duplicate', false, 'reference', v_ref,
    'amountKobo', p_amount_kobo, 'feeKobo', v_fee, 'totalDebitedKobo', v_total,
    'recipientUsername', v_recipient_name);
END;
$$;
-- Server-only: the Next.js API route verifies the user's session token and re-confirms
-- their password, then passes the verified user id. Browsers cannot call this directly.
REVOKE ALL ON FUNCTION public.send_money_by_uid(uuid, text, bigint, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.send_money_by_uid(uuid, text, bigint, text) TO service_role;

REVOKE ALL ON FUNCTION public.send_money_by_uid(uuid, text, bigint, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.send_money_by_uid(uuid, text, bigint, text) TO service_role;

COMMIT;
