-- SquadBet Pool: normalize disconnect sweeper schedule.
-- PROPOSED ONLY. Do not apply without reviewing and approving the SQL.

BEGIN;

-- Preserve the original five-minute deadline on reconnect.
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

    RETURN jsonb_build_object(
      'success', false, 'settled', false,
      'error', 'Disconnect settlement is still pending; presence update was not applied'
    );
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

DO $$
DECLARE
    v_job record;
BEGIN
    IF to_regprocedure('public.pool_sweep_disconnects()') IS NULL THEN
        RAISE EXCEPTION 'Required function public.pool_sweep_disconnects() is missing.';
    END IF;

    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron')
       AND to_regclass('cron.job') IS NOT NULL THEN
        FOR v_job IN
            SELECT jobid
            FROM cron.job
            WHERE jobname IN (
                'squadbet-pool-disconnect-sweeper-10s',
                'squadbet-pool-disconnect-sweeper'
            )
        LOOP
            PERFORM cron.unschedule(v_job.jobid);
        END LOOP;

        PERFORM cron.schedule(
        'squadbet-pool-disconnect-sweeper-10s',
        '10 seconds',
        'SELECT public.pool_sweep_disconnects();'
    );
    ELSE
        RAISE NOTICE 'pg_cron is not installed; schedule public.pool_sweep_disconnects() in Supabase Cron.';
    END IF;
END;
$$;

COMMIT;