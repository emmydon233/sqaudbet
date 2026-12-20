-- SquadBet: challenge acceptance - clear "insufficient funds" rejection.
-- REVIEW BEFORE RUNNING. Not applied to any database by the assistant.
--
-- What changes (compared with 202611050001_match_acceptance_fee_accounting.sql):
--   1. The ACCEPTING player's balance is checked first, and a shortfall raises
--      exactly: "Cannot accept challenge due to insufficient funds."
--      with SQLSTATE 'SB402' so the app can recognise it reliably.
--   2. If the challenger (sender) is the one who is short, a different message
--      and SQLSTATE 'SB403' are raised, so the acceptor is never told that
--      THEY lack funds when they do not.
--   3. Ludo challenges can no longer be accepted (Ludo is Coming Soon). This is the
--      only other behavioural change: 'Ludo' is removed from the accepted games.
--   4. Everything else is the same logic: row locks, 5% fee,
--      95% reservation, wallet_ledger rows, platform_earnings rows, match insert.
--
-- Financial impact: none on amounts, fees, ledger entries or settlement.
-- Only the order of two checks and the error text/code change. A rejected
-- acceptance raises an exception, so the whole transaction rolls back: no
-- match is created, no stake is deducted, no ledger/fee rows are written,
-- and the challenge stays 'pending'.
--
-- Atomicity: the challenge row and BOTH wallet rows are locked (FOR UPDATE)
-- before the balance is read, and the balance is debited in the same
-- transaction. A second concurrent acceptance using the same funds waits on the
-- wallet lock, then re-reads the reduced balance and is rejected.

BEGIN;

CREATE OR REPLACE FUNCTION public.accept_challenge_and_reserve_stakes(p_challenge_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_challenge public.challenges%ROWTYPE;
  v_stake_kobo bigint;
  v_fee_kobo bigint;
  v_net_kobo bigint;
  v_match_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO v_challenge
  FROM public.challenges
  WHERE id = p_challenge_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'Challenge not found'; END IF;
  IF v_challenge.recipient_id <> auth.uid() THEN
    RAISE EXCEPTION 'Only the invited player can accept this challenge';
  END IF;
  IF v_challenge.status <> 'pending' THEN
    RAISE EXCEPTION 'Challenge is no longer pending';
  END IF;
  IF v_challenge.sender_id = v_challenge.recipient_id THEN
    RAISE EXCEPTION 'Players must be different';
  END IF;
  IF v_challenge.game = 'Ludo' THEN
    RAISE EXCEPTION 'Ludo is Coming Soon and cannot be played yet';
  END IF;
  IF v_challenge.game NOT IN ('8-ball Pool','Whot') THEN
    RAISE EXCEPTION 'Unsupported game';
  END IF;
  IF v_challenge.stake_amount < 500
     OR v_challenge.stake_amount > 50000
     OR v_challenge.stake_amount <> trunc(v_challenge.stake_amount) THEN
    RAISE EXCEPTION 'Stake must be a whole naira amount between 500 and 50000';
  END IF;

  v_stake_kobo := (v_challenge.stake_amount * 100)::bigint;
  v_fee_kobo := (v_stake_kobo * 5) / 100;
  v_net_kobo := v_stake_kobo - v_fee_kobo;

  INSERT INTO public.wallets (user_id)
  VALUES (v_challenge.sender_id), (v_challenge.recipient_id)
  ON CONFLICT (user_id) DO NOTHING;

  -- Lock both wallets in a fixed order (prevents deadlocks) BEFORE reading
  -- any balance, so concurrent acceptances cannot reuse the same funds.
  PERFORM 1
  FROM public.wallets
  WHERE user_id IN (v_challenge.sender_id, v_challenge.recipient_id)
  ORDER BY user_id
  FOR UPDATE;

  -- Accepting player first: this is the check the user asked for.
  IF (SELECT available_balance_kobo FROM public.wallets
      WHERE user_id = v_challenge.recipient_id) < v_stake_kobo THEN
    RAISE EXCEPTION 'Cannot accept challenge due to insufficient funds.'
      USING ERRCODE = 'SB402';
  END IF;

  IF (SELECT available_balance_kobo FROM public.wallets
      WHERE user_id = v_challenge.sender_id) < v_stake_kobo THEN
    RAISE EXCEPTION 'The challenger no longer has enough funds for this stake. The challenge cannot be accepted.'
      USING ERRCODE = 'SB403';
  END IF;

  -- Remove the full original stake from available balance.
  -- Only the remaining 95% is reserved for the match.
  UPDATE public.wallets
  SET available_balance_kobo = available_balance_kobo - v_stake_kobo,
      reserved_balance_kobo = reserved_balance_kobo + v_net_kobo,
      updated_at = now()
  WHERE user_id IN (v_challenge.sender_id, v_challenge.recipient_id);

  UPDATE public.challenges
  SET status = 'accepted'
  WHERE id = v_challenge.id;

  INSERT INTO public.matches
    (challenge_id, player1_id, player2_id, game, stake_amount, status)
  VALUES
    (v_challenge.id, v_challenge.sender_id, v_challenge.recipient_id,
     v_challenge.game, v_challenge.stake_amount, 'lobby')
  ON CONFLICT (challenge_id) DO NOTHING
  RETURNING id INTO v_match_id;

  IF v_match_id IS NULL THEN
    RAISE EXCEPTION 'A match already exists for this challenge';
  END IF;

  -- Record the actual net reservation for each player.
  INSERT INTO public.wallet_ledger
    (user_id, reference, entry_type, amount_kobo, description)
  VALUES
    (v_challenge.sender_id,
     'stake-reserve:' || v_challenge.id::text || ':' || v_challenge.sender_id::text,
     'stake_reserve', v_net_kobo,
     '95% net stake reserved for match ' || v_match_id::text),
    (v_challenge.recipient_id,
     'stake-reserve:' || v_challenge.id::text || ':' || v_challenge.recipient_id::text,
     'stake_reserve', v_net_kobo,
     '95% net stake reserved for match ' || v_match_id::text);

  -- Record the 5% fee for each player exactly once.
  INSERT INTO public.wallet_ledger
    (user_id, reference, entry_type, amount_kobo, description)
  VALUES
    (v_challenge.sender_id,
     'stake-fee:' || v_challenge.id::text || ':' || v_challenge.sender_id::text,
     'adjustment', v_fee_kobo,
     '5% match acceptance fee for match ' || v_match_id::text),
    (v_challenge.recipient_id,
     'stake-fee:' || v_challenge.id::text || ':' || v_challenge.recipient_id::text,
     'adjustment', v_fee_kobo,
     '5% match acceptance fee for match ' || v_match_id::text);

  INSERT INTO public.platform_earnings
    (source_reference, amount_kobo, description)
  VALUES
    ('match-fee:' || v_challenge.id::text || ':' || v_challenge.sender_id::text,
     v_fee_kobo, '5% match acceptance fee from sender, match ' || v_match_id::text),
    ('match-fee:' || v_challenge.id::text || ':' || v_challenge.recipient_id::text,
     v_fee_kobo, '5% match acceptance fee from recipient, match ' || v_match_id::text);
END;
$$;

REVOKE ALL ON FUNCTION public.accept_challenge_and_reserve_stakes(uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_challenge_and_reserve_stakes(uuid)
  TO authenticated;

COMMIT;
