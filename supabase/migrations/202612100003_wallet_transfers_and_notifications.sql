-- SquadBet: wallet-to-wallet "Send Money" by SquadBet UID + in-app notifications.
-- REVIEW BEFORE RUNNING. Not applied to any database by the assistant.
-- Requires 202612100002 (profiles.squadbet_uid) to be applied first.
--
-- NEW TABLES (nothing existing is altered)
--   notifications     - in-app notifications (none existed in the project).
--   wallet_transfers  - one row per transfer: reference, parties, amount, fee.
-- NEW FUNCTIONS
--   lookup_transfer_recipient(sender, uid)  - returns recipient username for confirmation.
--   send_money_by_uid(sender, uid, amount_kobo, idempotency_key)
--
-- FEE (CONFIRMED REQUIREMENT): the SENDER pays a mandatory 5% fee on top of the
-- amount. The RECIPIENT receives the FULL transfer amount. Example: sending N5,000
-- debits the sender N5,250 (N5,000 + N250 fee), credits the recipient N5,000, and
-- records N250 in platform_earnings (same table the 5% match fee already uses).
-- The balance check is made against amount + fee.
-- LIMITS (confirmed by the owner): min N500, max N50,000 sent amount. 5% fee is added on top.
--
-- LEDGER: both sides are recorded in the EXISTING wallet_ledger, entry_type
-- 'adjustment' (the existing CHECK constraint has no transfer type and altering a
-- live constraint is deliberately avoided). The description/reference identify the
-- transfer ('transfer-out:<ref>' / 'transfer-in:<ref>'). Optional later: add
-- 'transfer_in'/'transfer_out' entry types.
--
-- SAFETY
--   * Execute is granted to service_role ONLY. The API route verifies the session
--     and password and passes the verified sender id; browsers cannot call it.
--   * Both wallet rows are locked FOR UPDATE in a fixed order (no deadlocks, no
--     double-spend). Balance is read only after locking; available_balance_kobo
--     already has CHECK >= 0 as a second guard.
--   * Debit, credit, 2 ledger rows, the transfer row and the recipient notification
--     are ONE transaction: all succeed or none do. The notification is inserted
--     last, so it can never exist for a failed transfer.
--   * Idempotency: unique (sender_id, idempotency_key). A repeated request returns
--     the original result and moves no money.
--   * Self-transfer, unknown UID, bad amount: rejected before any write.
--   * Reserved (in-match) funds are never touched: only available balance is used.

BEGIN;

CREATE TABLE IF NOT EXISTS public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  type text NOT NULL,
  title text NOT NULL,
  body text NOT NULL,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS notifications_user_created_idx ON public.notifications (user_id, created_at DESC);
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users read own notifications" ON public.notifications;
CREATE POLICY "Users read own notifications" ON public.notifications
  FOR SELECT TO authenticated USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users mark own notifications read" ON public.notifications;
CREATE POLICY "Users mark own notifications read" ON public.notifications
  FOR UPDATE TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
REVOKE ALL ON public.notifications FROM anon, authenticated;
GRANT SELECT ON public.notifications TO authenticated;
GRANT UPDATE (read_at) ON public.notifications TO authenticated;
GRANT ALL ON public.notifications TO service_role;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (SELECT 1 FROM pg_publication_tables
                     WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'notifications') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications;
  END IF;
END;
$$;

CREATE TABLE IF NOT EXISTS public.wallet_transfers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference text NOT NULL UNIQUE,
  sender_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  recipient_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  amount_kobo bigint NOT NULL CHECK (amount_kobo > 0),
  fee_kobo bigint NOT NULL DEFAULT 0 CHECK (fee_kobo >= 0),
  idempotency_key text NOT NULL,
  status text NOT NULL DEFAULT 'completed' CHECK (status = 'completed'),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT wallet_transfers_no_self CHECK (sender_id <> recipient_id),
  CONSTRAINT wallet_transfers_idem UNIQUE (sender_id, idempotency_key)
);
CREATE INDEX IF NOT EXISTS wallet_transfers_sender_idx ON public.wallet_transfers (sender_id, created_at DESC);
CREATE INDEX IF NOT EXISTS wallet_transfers_recipient_idx ON public.wallet_transfers (recipient_id, created_at DESC);
ALTER TABLE public.wallet_transfers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Parties read own transfers" ON public.wallet_transfers;
CREATE POLICY "Parties read own transfers" ON public.wallet_transfers
  FOR SELECT TO authenticated USING (auth.uid() IN (sender_id, recipient_id));
REVOKE ALL ON public.wallet_transfers FROM anon, authenticated;
GRANT SELECT ON public.wallet_transfers TO authenticated;
GRANT ALL ON public.wallet_transfers TO service_role;

CREATE OR REPLACE FUNCTION public.lookup_transfer_recipient(p_sender uuid, p_uid text)
RETURNS TABLE (username text, squadbet_uid text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_sender IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  RETURN QUERY
    SELECT p.username, p.squadbet_uid FROM public.profiles p
    WHERE p.squadbet_uid = upper(btrim(p_uid)) AND p.id <> p_sender;
END;
$$;
REVOKE ALL ON FUNCTION public.lookup_transfer_recipient(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.lookup_transfer_recipient(uuid, text) TO service_role;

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

COMMIT;
