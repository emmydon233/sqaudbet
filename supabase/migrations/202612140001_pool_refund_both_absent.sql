-- SquadBet Pool: refund when BOTH players are absent, even if nothing had flagged them yet.
-- PROPOSED - REVIEW BEFORE RUNNING. Requires 202612100001_pool_immediate_mutual_refund.
--
-- ROOT CAUSE: 202612100001 refunds only when both *_disconnected_at columns are set. A silent
-- connection loss sets neither. Without a scheduled sweep, the first player to return had the
-- other flagged by the heartbeat route, started a 5-minute countdown against them, and they
-- forfeited - although both had been gone.
--
-- CHANGES (no table/column/data changes; no wallet, fee or ledger statement is added or edited)
--   1. NEW pool_refund_if_both_absent: decides, then calls the EXISTING
--      pool_refund_both_disconnected (the only code that moves the money).
--   2. pool_presence: calls (1) before marking the caller present, and after a 'leave'.
--   3. pool_sweep_disconnects: calls (1) before flagging / resolving.
--
-- "Absent" = flagged disconnected, or no heartbeat for 20 s (the sweeper's existing threshold).
-- If the 5-minute deadline has already passed, the refund applies only when the second player
-- was also gone before that deadline; otherwise the existing forfeit rule stands.

BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.pool_refund_both_disconnected(uuid)') IS NULL THEN
    RAISE EXCEPTION 'Apply 202612100001_pool_immediate_mutual_refund.sql first. No changes applied.';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.pool_refund_if_both_absent(p_match_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_session public.pool_game_sessions%ROWTYPE;
  v_cutoff timestamptz := now() - interval '20 seconds';
  v_gone1 timestamptz;
  v_gone2 timestamptz;
BEGIN
  -- Same lock order as every other Pool function: match row, then session row.
  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND OR v_match.game <> '8-ball Pool' OR v_match.status <> 'in_progress' THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_session FROM public.pool_game_sessions WHERE match_id = p_match_id FOR UPDATE;
  IF NOT FOUND OR v_session.settlement_status <> 'pending' THEN
    RETURN NULL;
  END IF;

  IF NOT coalesce(v_session.player1_disconnected_at IS NOT NULL
        OR v_session.player1_last_seen < v_cutoff, false)
     OR NOT coalesce(v_session.player2_disconnected_at IS NOT NULL
        OR v_session.player2_last_seen < v_cutoff, false) THEN
    RETURN NULL;
  END IF;

  -- When each player actually went away (least() ignores NULLs).
  v_gone1 := CASE WHEN v_session.player1_disconnected_at IS NOT NULL THEN v_session.player1_disconnected_at ELSE v_session.player1_last_seen + interval '20 seconds' END;
  v_gone2 := CASE WHEN v_session.player2_disconnected_at IS NOT NULL THEN v_session.player2_disconnected_at ELSE v_session.player2_last_seen + interval '20 seconds' END;

  IF v_session.disconnect_deadline <= now()
     AND greatest(v_gone1, v_gone2) > v_session.disconnect_deadline THEN
    RETURN NULL; -- one player stayed past the deadline: the existing forfeit rule applies
  END IF;

  UPDATE public.pool_game_sessions
  SET player1_disconnected_at = coalesce(player1_disconnected_at, v_gone1),
      player2_disconnected_at = coalesce(player2_disconnected_at, v_gone2),
      updated_at = now()
  WHERE match_id = p_match_id;

  RETURN public.pool_refund_both_disconnected(p_match_id);
END;
$$;
REVOKE ALL ON FUNCTION public.pool_refund_if_both_absent(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pool_refund_if_both_absent(uuid) TO service_role;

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

  -- NEW: check for two absent players BEFORE this call marks the caller present again
  -- and before any single-player forfeit can be decided.
  v_refund := public.pool_refund_if_both_absent(p_match_id);
  IF v_refund IS NOT NULL THEN
    RETURN v_refund;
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

    -- NEW: the other player is already gone (flagged, or silent but not yet flagged).
    SELECT * INTO v_session FROM public.pool_game_sessions WHERE match_id = p_match_id;
    v_refund := public.pool_refund_if_both_absent(p_match_id);
    IF v_refund IS NOT NULL THEN
      RETURN v_refund || jsonb_build_object('deadline', v_session.disconnect_deadline);
    END IF;
    RETURN jsonb_build_object('success', true, 'deadline', v_session.disconnect_deadline);
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.pool_presence(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pool_presence(uuid, text, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.pool_sweep_disconnects()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row record;
  v_result jsonb;
  v_count integer := 0;
  v_now timestamptz := now();
BEGIN
  FOR v_row IN
    SELECT m.id AS match_id, m.player1_id
    FROM public.matches AS m
    JOIN public.pool_game_sessions AS s ON s.match_id = m.id
    WHERE m.game = '8-ball Pool'
      AND m.status = 'in_progress'
      AND s.settlement_status = 'pending'
      AND (
        (s.disconnect_deadline IS NOT NULL AND s.disconnect_deadline <= v_now)
        OR (s.player1_disconnected_at IS NOT NULL AND s.player2_disconnected_at IS NOT NULL)
        OR (s.player1_disconnected_at IS NULL
            AND s.player1_last_seen < v_now - interval '20 seconds')
        OR (s.player2_disconnected_at IS NULL
            AND s.player2_last_seen < v_now - interval '20 seconds')
      )
    ORDER BY m.id
    FOR UPDATE OF m SKIP LOCKED
  LOOP
    -- NEW: both players absent is a refund, decided before anyone can be forfeited.
    v_result := public.pool_refund_if_both_absent(v_row.match_id);
    IF v_result IS NOT NULL THEN
      IF coalesce((v_result ->> 'settled')::boolean, false) THEN
        v_count := v_count + 1;
      END IF;
      CONTINUE;
    END IF;

    UPDATE public.pool_game_sessions AS s
    SET player1_disconnected_at = CASE
          WHEN s.player1_disconnected_at IS NULL
            AND s.player1_last_seen < v_now - interval '20 seconds'
          THEN v_now ELSE s.player1_disconnected_at END,
        player2_disconnected_at = CASE
          WHEN s.player2_disconnected_at IS NULL
            AND s.player2_last_seen < v_now - interval '20 seconds'
          THEN v_now ELSE s.player2_disconnected_at END,
        disconnect_deadline = CASE
          WHEN (s.player1_disconnected_at IS NULL
                AND s.player1_last_seen < v_now - interval '20 seconds')
            OR (s.player2_disconnected_at IS NULL
                AND s.player2_last_seen < v_now - interval '20 seconds')
          THEN coalesce(s.disconnect_deadline, v_now + interval '5 minutes')
          ELSE s.disconnect_deadline END,
        updated_at = v_now
    WHERE s.match_id = v_row.match_id;

    v_result := public.pool_resolve_disconnect(v_row.match_id, v_row.player1_id);
    IF coalesce((v_result ->> 'settled')::boolean, false) THEN
      v_count := v_count + 1;
    END IF;
  END LOOP;
  RETURN v_count;
END;
$$;
REVOKE ALL ON FUNCTION public.pool_sweep_disconnects() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pool_sweep_disconnects() TO service_role;

COMMIT;
