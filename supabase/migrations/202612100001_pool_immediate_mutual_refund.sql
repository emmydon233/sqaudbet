-- SquadBet Pool: IMMEDIATE refund when BOTH players are disconnected.
-- REVIEW BEFORE RUNNING. Not applied to any database by the assistant.
--
-- ROOT CAUSE (verified in 202611040004_pool_live_schema_compatible.sql):
--   pool_resolve_disconnect() returned "not settled" until disconnect_deadline
--   (5 minutes) had passed, even when BOTH players were already flagged
--   disconnected. The mutual refund therefore only ever ran after 5 minutes,
--   and only if a sweep/heartbeat happened to call it afterwards.
--
-- WHAT THIS MIGRATION CHANGES
--   1. NEW   pool_refund_both_disconnected(match_id)  - atomic, idempotent refund.
--   2. REPLACED pool_resolve_disconnect  - refunds immediately when both players
--      are disconnected (no waiting for the 5-minute deadline). The single-player
--      5-minute forfeit rule is unchanged. A forfeit win is now also recorded in
--      wallet_ledger (entry_type 'payout').
--   3. REPLACED pool_presence  - a 'leave' that makes both players absent refunds
--      at once instead of waiting for the next sweep.
--   4. OPTIONAL fast sweeper (every 10 s) when pg_cron is installed.
--
-- MONEY RULES (unchanged amounts): each player is refunded the per-player NET
-- stake already held in reserved_balance_kobo (stake_net_kobo = 95% of stake, e.g.
-- N950 on a N1,000 stake). The 5% entry fee already taken at acceptance stays
-- with the platform; no second fee is charged. Total refunded for N1,000 stakes
-- = N1,900.
--
-- SAFETY: matches row + session row + both wallet rows are locked FOR UPDATE;
-- settlement_status flips 'pending' -> 'settled' in the same transaction, so a
-- second/concurrent call returns "already settled" and writes nothing. Refund
-- references ('pool-refund:<match>:<user>') are unique, so a duplicate insert
-- would fail and roll the whole transaction back. Because the session is marked
-- settled and matches.status becomes 'cancelled', pool_commit_authoritative_shot
-- (which requires status 'in_progress' and settlement 'pending') can never pay
-- a winner afterwards, and the forfeit path can never run after a refund.
--
-- NOTE ON STATUS NAMES: the final match status stays 'cancelled' (what the
-- existing code already uses, as the live CHECK constraint on matches.status is
-- not visible in the repo). The specific reason is stored in
-- pool_game_sessions.end_reason = 'both_disconnected_refund'.

BEGIN;

CREATE OR REPLACE FUNCTION public.pool_refund_both_disconnected(p_match_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_session public.pool_game_sessions%ROWTYPE;
  v_net bigint;
  v_reserved1 bigint;
  v_reserved2 bigint;
  v_ref1 text;
  v_ref2 text;
BEGIN
  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND OR v_match.game <> '8-ball Pool' THEN
    RAISE EXCEPTION 'Pool match not found';
  END IF;

  SELECT * INTO v_session FROM public.pool_game_sessions
  WHERE match_id = p_match_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pool session not found'; END IF;

  -- Idempotent: anything already settled (win, forfeit or an earlier refund) is final.
  IF v_session.settlement_status = 'settled' THEN
    RETURN jsonb_build_object('success', true, 'settled', true,
      'result', CASE WHEN v_session.end_reason = 'both_disconnected_refund' THEN 'refund' ELSE 'already_settled' END,
      'winnerId', v_session.winner_id, 'reason', v_session.end_reason);
  END IF;

  IF v_match.status <> 'in_progress'
     OR v_session.player1_disconnected_at IS NULL
     OR v_session.player2_disconnected_at IS NULL THEN
    RETURN jsonb_build_object('success', true, 'settled', false,
      'reason', 'Both players are not disconnected');
  END IF;

  v_net := (v_session.game_state ->> 'stake_net_kobo')::bigint;
  IF v_net IS NULL OR v_net <= 0 THEN
    RAISE EXCEPTION 'Pool net stake is missing or invalid; refund stopped';
  END IF;

  v_ref1 := 'pool-refund:' || p_match_id::text || ':' || v_match.player1_id::text;
  v_ref2 := 'pool-refund:' || p_match_id::text || ':' || v_match.player2_id::text;

  IF EXISTS (SELECT 1 FROM public.wallet_ledger WHERE reference IN (v_ref1, v_ref2))
     OR EXISTS (SELECT 1 FROM public.wallet_transactions WHERE reference IN (v_ref1, v_ref2)) THEN
    RAISE EXCEPTION 'Refund transaction already exists while Pool session is unsettled';
  END IF;
  IF EXISTS (SELECT 1 FROM public.wallet_transactions WHERE reference IN (
       'pool-disconnect-win:' || p_match_id::text,
       'pool-disconnect-loss:' || p_match_id::text)) THEN
    RAISE EXCEPTION 'A winner payout already exists for this match; refund refused';
  END IF;

  PERFORM 1 FROM public.wallets
  WHERE user_id IN (v_match.player1_id, v_match.player2_id)
  ORDER BY user_id FOR UPDATE;
  SELECT reserved_balance_kobo INTO v_reserved1 FROM public.wallets WHERE user_id = v_match.player1_id;
  SELECT reserved_balance_kobo INTO v_reserved2 FROM public.wallets WHERE user_id = v_match.player2_id;
  IF coalesce(v_reserved1, 0) < v_net OR coalesce(v_reserved2, 0) < v_net THEN
    RAISE EXCEPTION 'Reserved Pool stake is inconsistent; refund stopped';
  END IF;

  -- Both refunds happen in this one transaction: both succeed or both roll back.
  UPDATE public.wallets
  SET reserved_balance_kobo = reserved_balance_kobo - v_net,
      available_balance_kobo = available_balance_kobo + v_net,
      updated_at = now()
  WHERE user_id IN (v_match.player1_id, v_match.player2_id);

  INSERT INTO public.wallet_ledger (user_id, reference, entry_type, amount_kobo, description)
  VALUES
    (v_match.player1_id, v_ref1, 'refund', v_net,
     '8-Ball Pool net stake refund after both players disconnected, match ' || p_match_id::text),
    (v_match.player2_id, v_ref2, 'refund', v_net,
     '8-Ball Pool net stake refund after both players disconnected, match ' || p_match_id::text);

  INSERT INTO public.wallet_transactions
    (user_id, transaction_type, amount_kobo, status, reference, description, metadata)
  VALUES
    (v_match.player1_id, 'refund', v_net, 'completed', v_ref1,
     '8-Ball Pool net stake refund after both players disconnected',
     jsonb_build_object('match_id', p_match_id)),
    (v_match.player2_id, 'refund', v_net, 'completed', v_ref2,
     '8-Ball Pool net stake refund after both players disconnected',
     jsonb_build_object('match_id', p_match_id));

  UPDATE public.pool_game_sessions
  SET settlement_status = 'settled', winner_id = NULL,
      end_reason = 'both_disconnected_refund', disconnect_deadline = NULL,
      updated_at = now()
  WHERE match_id = p_match_id AND settlement_status = 'pending';
  UPDATE public.matches SET status = 'cancelled', updated_at = now() WHERE id = p_match_id;

  RETURN jsonb_build_object('success', true, 'settled', true, 'result', 'refund');
END;
$$;
REVOKE ALL ON FUNCTION public.pool_refund_both_disconnected(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pool_refund_both_disconnected(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.pool_resolve_disconnect(p_match_id uuid, p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_session public.pool_game_sessions%ROWTYPE;
  v_net bigint;
  v_winner uuid;
  v_loser uuid;
  v_reserved1 bigint;
  v_reserved2 bigint;
BEGIN
  IF p_user_id IS NULL OR (auth.uid() IS NOT NULL AND auth.uid() <> p_user_id) THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND OR v_match.game <> '8-ball Pool' THEN
    RAISE EXCEPTION 'Pool match not found';
  END IF;
  IF p_user_id NOT IN (v_match.player1_id, v_match.player2_id) THEN
    RAISE EXCEPTION 'You are not part of this match';
  END IF;

  SELECT * INTO v_session FROM public.pool_game_sessions WHERE match_id = p_match_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pool session not found'; END IF;
  IF v_session.settlement_status = 'settled' THEN
    RETURN jsonb_build_object('success', true, 'settled', true,
      'winnerId', v_session.winner_id, 'reason', v_session.end_reason);
  END IF;

  -- BOTH players gone (and the second one left within the original window, or no
  -- deadline has passed yet): refund NOW. This takes priority over the 5-minute
  -- single-player forfeit. (Row locks are re-entrant in the same transaction.)
  IF v_session.player1_disconnected_at IS NOT NULL
     AND v_session.player2_disconnected_at IS NOT NULL
     AND (v_session.disconnect_deadline IS NULL
          OR greatest(v_session.player1_disconnected_at, v_session.player2_disconnected_at)
             <= v_session.disconnect_deadline) THEN
    RETURN public.pool_refund_both_disconnected(p_match_id);
  END IF;

  IF v_session.disconnect_deadline IS NULL OR v_session.disconnect_deadline > now() THEN
    RETURN jsonb_build_object('success', true, 'settled', false,
      'deadline', v_session.disconnect_deadline);
  END IF;

  -- Single-player forfeit after the 5-minute deadline (unchanged rule): the player
  -- whose first disconnect was on/before the deadline forfeits.
  IF v_session.player1_disconnected_at IS NOT NULL
     AND v_session.player1_disconnected_at <= v_session.disconnect_deadline
     AND (v_session.player2_disconnected_at IS NULL
          OR v_session.player2_disconnected_at > v_session.disconnect_deadline) THEN
    v_winner := v_match.player2_id;
  ELSIF v_session.player2_disconnected_at IS NOT NULL
     AND v_session.player2_disconnected_at <= v_session.disconnect_deadline
     AND (v_session.player1_disconnected_at IS NULL
          OR v_session.player1_disconnected_at > v_session.disconnect_deadline) THEN
    v_winner := v_match.player1_id;
  ELSE
    RETURN jsonb_build_object('success', true, 'settled', false,
      'error', 'Disconnect timestamps do not identify a valid forfeiting player');
  END IF;
  v_loser := CASE WHEN v_winner = v_match.player1_id THEN v_match.player2_id ELSE v_match.player1_id END;

  v_net := (v_session.game_state ->> 'stake_net_kobo')::bigint;
  IF v_net IS NULL OR v_net <= 0 THEN
    RAISE EXCEPTION 'Pool net stake is missing or invalid; settlement stopped';
  END IF;

  IF EXISTS (SELECT 1 FROM public.wallet_transactions WHERE reference IN (
       'pool-disconnect-win:' || p_match_id::text,
       'pool-disconnect-loss:' || p_match_id::text))
     OR EXISTS (SELECT 1 FROM public.wallet_ledger
                WHERE reference = 'pool-disconnect-win:' || p_match_id::text || ':' || v_winner::text)
     OR EXISTS (SELECT 1 FROM public.wallet_ledger WHERE reference IN (
       'pool-refund:' || p_match_id::text || ':' || v_match.player1_id::text,
       'pool-refund:' || p_match_id::text || ':' || v_match.player2_id::text)) THEN
    RAISE EXCEPTION 'A payout or refund already exists while Pool session is unsettled';
  END IF;

  PERFORM 1 FROM public.wallets
  WHERE user_id IN (v_match.player1_id, v_match.player2_id)
  ORDER BY user_id FOR UPDATE;
  SELECT reserved_balance_kobo INTO v_reserved1 FROM public.wallets WHERE user_id = v_match.player1_id;
  SELECT reserved_balance_kobo INTO v_reserved2 FROM public.wallets WHERE user_id = v_match.player2_id;
  IF coalesce(v_reserved1, 0) < v_net OR coalesce(v_reserved2, 0) < v_net THEN
    RAISE EXCEPTION 'Reserved Pool stake is inconsistent; settlement stopped';
  END IF;

  UPDATE public.wallets
  SET reserved_balance_kobo = reserved_balance_kobo - v_net, updated_at = now()
  WHERE user_id IN (v_match.player1_id, v_match.player2_id);
  UPDATE public.wallets
  SET available_balance_kobo = available_balance_kobo + (v_net * 2), updated_at = now()
  WHERE user_id = v_winner;

  INSERT INTO public.wallet_ledger (user_id, reference, entry_type, amount_kobo, description)
  VALUES (v_winner, 'pool-disconnect-win:' || p_match_id::text || ':' || v_winner::text,
          'payout', v_net * 2,
          '8-Ball Pool winner payout after opponent failed to reconnect, match ' || p_match_id::text);

  INSERT INTO public.wallet_transactions
    (user_id, transaction_type, amount_kobo, status, reference, description, metadata)
  VALUES
    (v_winner, 'stake_won', v_net * 2, 'completed',
     'pool-disconnect-win:' || p_match_id::text,
     '8-Ball Pool winner payout after opponent failed to reconnect',
     jsonb_build_object('match_id', p_match_id)),
    (v_loser, 'stake_lost', v_net, 'completed',
     'pool-disconnect-loss:' || p_match_id::text,
     '8-Ball Pool stake lost after opponent failed to reconnect',
     jsonb_build_object('match_id', p_match_id));

  UPDATE public.pool_game_sessions
  SET settlement_status = 'settled', winner_id = v_winner,
      end_reason = 'disconnect_forfeit', updated_at = now()
  WHERE match_id = p_match_id AND settlement_status = 'pending';
  UPDATE public.matches SET status = 'completed', updated_at = now() WHERE id = p_match_id;
  RETURN jsonb_build_object('success', true, 'settled', true,
    'result', 'forfeit', 'winnerId', v_winner);
END;
$$;
REVOKE ALL ON FUNCTION public.pool_resolve_disconnect(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pool_resolve_disconnect(uuid, uuid) TO service_role;

-- pool_presence: identical to 202611040004 except that a 'leave' which leaves BOTH
-- players absent triggers the immediate refund.
CREATE OR REPLACE FUNCTION public.pool_presence(p_match_id uuid, p_action text, p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_session public.pool_game_sessions%ROWTYPE;
  v_me uuid := coalesce(auth.uid(), p_user_id);
  v_now timestamptz := now();
  v_refund jsonb;
BEGIN
  IF v_me IS NULL OR (auth.uid() IS NOT NULL AND auth.uid() <> p_user_id) THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_action NOT IN ('heartbeat', 'leave') THEN
    RAISE EXCEPTION 'Unsupported presence action';
  END IF;

  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND OR v_match.game <> '8-ball Pool'
     OR v_me NOT IN (v_match.player1_id, v_match.player2_id) THEN
    RAISE EXCEPTION 'Pool match not found or unauthorized';
  END IF;
  SELECT * INTO v_session FROM public.pool_game_sessions WHERE match_id = p_match_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pool session not found'; END IF;
  IF v_session.settlement_status = 'settled' THEN
    RETURN jsonb_build_object('success', true, 'settled', true,
      'winnerId', v_session.winner_id, 'reason', v_session.end_reason);
  END IF;

  IF v_session.disconnect_deadline IS NOT NULL AND v_session.disconnect_deadline <= v_now THEN
    PERFORM public.pool_resolve_disconnect(p_match_id, v_me);
    SELECT * INTO v_session FROM public.pool_game_sessions WHERE match_id = p_match_id FOR UPDATE;
    IF v_session.settlement_status = 'settled' THEN
      RETURN jsonb_build_object('success', true, 'settled', true,
        'winnerId', v_session.winner_id, 'reason', v_session.end_reason);
    END IF;
  END IF;

  IF v_match.status <> 'in_progress' THEN
    RETURN jsonb_build_object('success', true, 'settled', false, 'lobby', true);
  END IF;

  IF p_action = 'heartbeat' THEN
    UPDATE public.pool_game_sessions
    SET player1_last_seen = CASE WHEN v_me = v_match.player1_id THEN v_now ELSE player1_last_seen END,
        player2_last_seen = CASE WHEN v_me = v_match.player2_id THEN v_now ELSE player2_last_seen END,
        player1_disconnected_at = CASE WHEN v_me = v_match.player1_id THEN NULL ELSE player1_disconnected_at END,
        player2_disconnected_at = CASE WHEN v_me = v_match.player2_id THEN NULL ELSE player2_disconnected_at END,
        disconnect_deadline = CASE
          WHEN v_me = v_match.player1_id AND player1_disconnected_at IS NOT NULL
            THEN CASE WHEN player2_disconnected_at IS NOT NULL THEN disconnect_deadline ELSE NULL END
          WHEN v_me = v_match.player2_id AND player2_disconnected_at IS NOT NULL
            THEN CASE WHEN player1_disconnected_at IS NOT NULL THEN disconnect_deadline ELSE NULL END
          ELSE disconnect_deadline
        END,
        updated_at = v_now
    WHERE match_id = p_match_id;
    RETURN jsonb_build_object('success', true, 'returned', true);
  ELSE
    UPDATE public.pool_game_sessions
    SET player1_disconnected_at = CASE WHEN v_me = v_match.player1_id
          THEN coalesce(player1_disconnected_at, v_now) ELSE player1_disconnected_at END,
        player2_disconnected_at = CASE WHEN v_me = v_match.player2_id
          THEN coalesce(player2_disconnected_at, v_now) ELSE player2_disconnected_at END,
        disconnect_deadline = coalesce(disconnect_deadline, v_now + interval '5 minutes'),
        updated_at = v_now
    WHERE match_id = p_match_id;

    -- The other player is already gone: this is a mutual disconnect. Refund now.
    SELECT * INTO v_session FROM public.pool_game_sessions WHERE match_id = p_match_id;
    IF v_session.player1_disconnected_at IS NOT NULL AND v_session.player2_disconnected_at IS NOT NULL THEN
      v_refund := public.pool_refund_both_disconnected(p_match_id);
      RETURN v_refund || jsonb_build_object('deadline', v_session.disconnect_deadline);
    END IF;
    RETURN jsonb_build_object('success', true, 'deadline', v_session.disconnect_deadline);
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.pool_presence(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pool_presence(uuid, text, uuid) TO authenticated, service_role;

-- Optional: run the existing sweeper every 10 seconds (pg_cron >= 1.5 supports
-- seconds). If pg_cron or the seconds syntax is unavailable this only raises a
-- NOTICE; configure public.pool_sweep_disconnects() in Supabase Cron instead.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'squadbet-pool-disconnect-sweeper-10s') THEN
        PERFORM cron.schedule('squadbet-pool-disconnect-sweeper-10s', '10 seconds',
                              'select public.pool_sweep_disconnects();');
      END IF;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'Could not schedule 10-second sweeper (%). Use a 1-minute schedule.', SQLERRM;
    END;
  ELSE
    RAISE NOTICE 'pg_cron is not enabled; schedule public.pool_sweep_disconnects() manually.';
  END IF;
END;
$$;

COMMIT;
