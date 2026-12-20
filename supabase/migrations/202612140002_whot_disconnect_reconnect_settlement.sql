-- SquadBet Whot: server-enforced pause/reconnect, immediate mutual refund,
-- and five-minute forfeit. PROPOSED ONLY; do not run without reviewing.
-- Uses the existing settlement function so wallet, fee and ledger rules remain
-- centralized in the current Whot accounting implementation.

BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.settle_whot_match(uuid,uuid,boolean,text)') IS NULL THEN
    RAISE EXCEPTION 'Required existing public.settle_whot_match(uuid,uuid,boolean,text) was not found. No changes applied.';
  END IF;
  IF to_regclass('public.whot_game_sessions') IS NULL THEN
    RAISE EXCEPTION 'whot_game_sessions was not found. No changes applied.';
  END IF;
END;
$$;

ALTER TABLE public.whot_game_sessions
  ADD COLUMN IF NOT EXISTS disconnect_deadline timestamptz;

CREATE OR REPLACE FUNCTION public.whot_resolve_disconnect(p_match_id uuid, p_user_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_session public.whot_game_sessions%ROWTYPE;
  v_winner uuid;
  v_first timestamptz;
  v_second timestamptz;
  v_settled boolean;
BEGIN
  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND OR lower(v_match.game) <> 'whot' OR v_match.status <> 'in_progress' THEN
    RETURN jsonb_build_object('success', false, 'settled', false, 'error', 'Whot match is not active');
  END IF;
  IF p_user_id IS NOT NULL AND p_user_id NOT IN (v_match.player1_id, v_match.player2_id) THEN
    RAISE EXCEPTION 'Not a Whot match participant';
  END IF;
  SELECT * INTO v_session FROM public.whot_game_sessions WHERE match_id = p_match_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Whot session not found'; END IF;
  IF v_session.settlement_status <> 'pending' THEN
    RETURN jsonb_build_object('success', true, 'settled', true, 'winnerId', v_session.winner_id, 'reason', v_session.end_reason);
  END IF;

  v_first := least(v_session.player1_disconnected_at, v_session.player2_disconnected_at);
  v_second := greatest(v_session.player1_disconnected_at, v_session.player2_disconnected_at);

  -- Both were recorded absent inside the original reconnect window: refund both
  -- through the existing settlement routine, immediately and exactly once.
  IF v_session.player1_disconnected_at IS NOT NULL
     AND v_session.player2_disconnected_at IS NOT NULL
     AND (v_session.disconnect_deadline IS NULL OR v_second <= v_session.disconnect_deadline) THEN
    v_settled := public.settle_whot_match(p_match_id, NULL, true, 'both_disconnected_refund');
    SELECT * INTO v_session
    FROM public.whot_game_sessions
    WHERE match_id = p_match_id
    FOR UPDATE;

    IF v_session.settlement_status <> 'pending' THEN
      RETURN jsonb_build_object(
        'success', true, 'settled', true, 'result', 'refund',
        'winnerId', v_session.winner_id, 'reason', v_session.end_reason
      );
    END IF;

    RETURN jsonb_build_object(
      'success', false, 'settled', false,
      'error', CASE WHEN coalesce(v_settled, false)
        THEN 'Settlement routine returned true but the session is not settled'
        ELSE 'Settlement routine did not settle the mutual refund'
      END,
      'deadline', v_session.disconnect_deadline
    );
  END IF;

  IF v_session.disconnect_deadline IS NULL OR v_session.disconnect_deadline > now() THEN
    RETURN jsonb_build_object('success', true, 'settled', false, 'deadline', v_session.disconnect_deadline);
  END IF;

  -- The original disconnecting player forfeits. A second disconnect after the
  -- deadline cannot turn a forfeit into a refund.
  IF v_session.player1_disconnected_at IS NOT NULL
     AND v_session.player1_disconnected_at <= v_session.disconnect_deadline
     AND (v_session.player2_disconnected_at IS NULL OR v_session.player2_disconnected_at > v_session.disconnect_deadline) THEN
    v_winner := v_match.player2_id;
  ELSIF v_session.player2_disconnected_at IS NOT NULL
     AND v_session.player2_disconnected_at <= v_session.disconnect_deadline
     AND (v_session.player1_disconnected_at IS NULL OR v_session.player1_disconnected_at > v_session.disconnect_deadline) THEN
    v_winner := v_match.player1_id;
  ELSE
    RETURN jsonb_build_object('success', true, 'settled', false, 'error', 'Disconnect timestamps do not identify a valid forfeiting player');
  END IF;

  v_settled := public.settle_whot_match(p_match_id, v_winner, false, 'disconnect_forfeit');
  SELECT * INTO v_session
  FROM public.whot_game_sessions
  WHERE match_id = p_match_id
  FOR UPDATE;

  IF v_session.settlement_status <> 'pending' THEN
    RETURN jsonb_build_object(
      'success', true, 'settled', true, 'result', 'forfeit',
      'winnerId', v_session.winner_id, 'reason', v_session.end_reason
    );
  END IF;

  RETURN jsonb_build_object(
    'success', false, 'settled', false,
    'error', CASE WHEN coalesce(v_settled, false)
      THEN 'Settlement routine returned true but the session is not settled'
      ELSE 'Settlement routine did not settle the disconnect forfeit'
    END,
    'deadline', v_session.disconnect_deadline
  );
END;
$$;
REVOKE ALL ON FUNCTION public.whot_resolve_disconnect(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whot_resolve_disconnect(uuid, uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.whot_presence(p_match_id uuid, p_action text, p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_session public.whot_game_sessions%ROWTYPE;
  v_me uuid := coalesce(auth.uid(), p_user_id);
  v_now timestamptz := now();
  v_mine timestamptz;
  v_other timestamptz;
  v_other_seen timestamptz;
  v_my_seen timestamptz;
  v_other_id uuid;
  v_gone timestamptz;
  v_deadline timestamptz;
  v_result jsonb;
  v_state jsonb;
BEGIN
  IF v_me IS NULL OR (auth.uid() IS NOT NULL AND auth.uid() <> p_user_id) THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF p_action NOT IN ('heartbeat', 'leave') THEN RAISE EXCEPTION 'Unsupported Whot presence action'; END IF;

  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND OR lower(v_match.game) <> 'whot' OR v_me NOT IN (v_match.player1_id, v_match.player2_id) THEN RAISE EXCEPTION 'Whot match not found or unauthorized'; END IF;
  SELECT * INTO v_session FROM public.whot_game_sessions WHERE match_id = p_match_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Whot session not found'; END IF;
  IF v_session.settlement_status <> 'pending' THEN
    RETURN jsonb_build_object('success', true, 'settled', true, 'winnerId', v_session.winner_id, 'reason', v_session.end_reason);
  END IF;
  IF v_match.status <> 'in_progress' THEN RETURN jsonb_build_object('success', true, 'settled', false, 'lobby', true); END IF;

  -- A second disconnect should already have been refunded by the exit/sweeper
  -- path. Recheck it here as a race-safe backstop before clearing a heartbeat.
  IF v_session.player1_disconnected_at IS NOT NULL AND v_session.player2_disconnected_at IS NOT NULL THEN
    v_result := public.whot_resolve_disconnect(p_match_id, v_me);
    SELECT * INTO v_session FROM public.whot_game_sessions WHERE match_id = p_match_id FOR UPDATE;
    RETURN v_result; -- do not continue into the heartbeat update after resolving
  END IF;

  IF v_me = v_match.player1_id THEN
    v_mine := v_session.player1_disconnected_at; v_other := v_session.player2_disconnected_at;
    v_my_seen := v_session.player1_last_seen;
    v_other_seen := v_session.player2_last_seen; v_other_id := v_match.player2_id;
  ELSE
    v_mine := v_session.player2_disconnected_at; v_other := v_session.player1_disconnected_at;
    v_my_seen := v_session.player2_last_seen;
    v_other_seen := v_session.player1_last_seen; v_other_id := v_match.player1_id;
  END IF;

  -- A returning player cannot beat an already-expired deadline by heartbeating.
  IF v_session.disconnect_deadline IS NOT NULL AND v_session.disconnect_deadline <= v_now THEN
    v_result := public.whot_resolve_disconnect(p_match_id, v_me);
    SELECT * INTO v_session FROM public.whot_game_sessions WHERE match_id = p_match_id FOR UPDATE;
    RETURN v_result; -- do not continue into the heartbeat update after resolving
  END IF;

  IF p_action = 'heartbeat' THEN
    -- Derive both absence times before clearing this returning heartbeat.
    v_gone := v_other;
    IF v_gone IS NULL AND v_other_seen IS NOT NULL
       AND v_other_seen < v_now - interval '20 seconds' THEN
      v_gone := v_other_seen + interval '20 seconds';
    END IF;

    IF v_mine IS NULL AND v_my_seen IS NOT NULL
       AND v_my_seen < v_now - interval '20 seconds' THEN
      v_mine := v_my_seen + interval '20 seconds';
    END IF;

    -- Record the opponent's absence even if this caller has already returned.
    IF v_gone IS NOT NULL THEN
      v_deadline := coalesce(
        v_session.disconnect_deadline,
        least(v_mine, v_gone) + interval '5 minutes'
      );

      IF v_me = v_match.player1_id THEN
        UPDATE public.whot_game_sessions
        SET player1_disconnected_at = coalesce(player1_disconnected_at, v_mine),
            player2_disconnected_at = coalesce(player2_disconnected_at, v_gone),
            disconnect_deadline = coalesce(disconnect_deadline, v_deadline),
            updated_at = v_now
        WHERE match_id = p_match_id AND settlement_status = 'pending';
      ELSE
        UPDATE public.whot_game_sessions
        SET player2_disconnected_at = coalesce(player2_disconnected_at, v_mine),
            player1_disconnected_at = coalesce(player1_disconnected_at, v_gone),
            disconnect_deadline = coalesce(disconnect_deadline, v_deadline),
            updated_at = v_now
        WHERE match_id = p_match_id AND settlement_status = 'pending';
      END IF;

      -- If both players were absent, resolve before clearing either flag.
      IF v_mine IS NOT NULL THEN
        v_result := public.whot_resolve_disconnect(p_match_id, v_me);
        SELECT * INTO v_session
        FROM public.whot_game_sessions
        WHERE match_id = p_match_id
        FOR UPDATE;
        RETURN v_result;
      END IF;
    END IF;

    IF v_me = v_match.player1_id THEN
      UPDATE public.whot_game_sessions
      SET player1_last_seen = v_now, player1_disconnected_at = NULL,
          disconnect_deadline = CASE WHEN player2_disconnected_at IS NULL THEN NULL ELSE disconnect_deadline END,
          game_state = CASE WHEN player2_disconnected_at IS NULL THEN game_state - 'pauseStartedAt' ELSE game_state END,
          updated_at = v_now WHERE match_id = p_match_id AND settlement_status = 'pending';
    ELSE
      UPDATE public.whot_game_sessions
      SET player2_last_seen = v_now, player2_disconnected_at = NULL,
          disconnect_deadline = CASE WHEN player1_disconnected_at IS NULL THEN NULL ELSE disconnect_deadline END,
          game_state = CASE WHEN player1_disconnected_at IS NULL THEN game_state - 'pauseStartedAt' ELSE game_state END,
          updated_at = v_now WHERE match_id = p_match_id AND settlement_status = 'pending';
    END IF;
    RETURN jsonb_build_object('success', true, 'returned', true);
  END IF;

  -- Explicit leave. If the opponent's heartbeat is already stale, record both
  -- absences and resolve immediately rather than starting a fresh timer.
  v_gone := CASE WHEN v_other IS NULL AND v_other_seen IS NOT NULL AND v_other_seen < v_now - interval '20 seconds'
                 THEN v_other_seen + interval '20 seconds' ELSE v_other END;
  v_state := coalesce(v_session.game_state, '{}'::jsonb);
  IF v_mine IS NULL AND v_other IS NULL THEN
    v_state := jsonb_set(v_state, '{pauseStartedAt}', to_jsonb((extract(epoch FROM coalesce(v_gone, v_now)) * 1000)::bigint), true);
  END IF;
  IF v_me = v_match.player1_id THEN
    UPDATE public.whot_game_sessions
    SET player1_disconnected_at = coalesce(player1_disconnected_at, v_now),
        player2_disconnected_at = coalesce(player2_disconnected_at, v_gone),
        disconnect_deadline = coalesce(disconnect_deadline, least(v_now, coalesce(v_other, v_gone)) + interval '5 minutes'),
        game_state = v_state, updated_at = v_now WHERE match_id = p_match_id AND settlement_status = 'pending';
  ELSE
    UPDATE public.whot_game_sessions
    SET player2_disconnected_at = coalesce(player2_disconnected_at, v_now),
        player1_disconnected_at = coalesce(player1_disconnected_at, v_gone),
        disconnect_deadline = coalesce(disconnect_deadline, least(v_now, coalesce(v_other, v_gone)) + interval '5 minutes'),
        game_state = v_state, updated_at = v_now WHERE match_id = p_match_id AND settlement_status = 'pending';
  END IF;

  SELECT * INTO v_session FROM public.whot_game_sessions WHERE match_id = p_match_id FOR UPDATE;
  IF v_session.player1_disconnected_at IS NOT NULL AND v_session.player2_disconnected_at IS NOT NULL THEN
    v_result := public.whot_resolve_disconnect(p_match_id, v_me);
    RETURN v_result || jsonb_build_object('deadline', v_session.disconnect_deadline);
  END IF;
  RETURN jsonb_build_object('success', true, 'settled', false, 'deadline', v_session.disconnect_deadline);
END;
$$;
REVOKE ALL ON FUNCTION public.whot_presence(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whot_presence(uuid, text, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.whot_sweep_disconnects()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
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
    FROM public.matches m JOIN public.whot_game_sessions s ON s.match_id = m.id
    WHERE lower(m.game) = 'whot' AND m.status = 'in_progress' AND s.settlement_status = 'pending'
      AND ((s.disconnect_deadline IS NOT NULL AND s.disconnect_deadline <= v_now)
        OR (s.player1_disconnected_at IS NULL AND s.player1_last_seen < v_now - interval '20 seconds')
        OR (s.player2_disconnected_at IS NULL AND s.player2_last_seen < v_now - interval '20 seconds'))
    ORDER BY m.id FOR UPDATE OF m SKIP LOCKED
  LOOP
    UPDATE public.whot_game_sessions s
    SET player1_disconnected_at = CASE WHEN s.player1_disconnected_at IS NULL AND s.player1_last_seen < v_now - interval '20 seconds' THEN s.player1_last_seen + interval '20 seconds' ELSE s.player1_disconnected_at END,
        player2_disconnected_at = CASE WHEN s.player2_disconnected_at IS NULL AND s.player2_last_seen < v_now - interval '20 seconds' THEN s.player2_last_seen + interval '20 seconds' ELSE s.player2_disconnected_at END,
        disconnect_deadline = coalesce(s.disconnect_deadline,
          least(CASE WHEN s.player1_disconnected_at IS NOT NULL THEN s.player1_disconnected_at WHEN s.player1_last_seen < v_now - interval '20 seconds' THEN s.player1_last_seen + interval '20 seconds' END,
                CASE WHEN s.player2_disconnected_at IS NOT NULL THEN s.player2_disconnected_at WHEN s.player2_last_seen < v_now - interval '20 seconds' THEN s.player2_last_seen + interval '20 seconds' END) + interval '5 minutes'),
        updated_at = v_now
    WHERE s.match_id = v_row.match_id AND s.settlement_status = 'pending';

    v_result := public.whot_resolve_disconnect(v_row.match_id, v_row.player1_id);
    IF coalesce((v_result->>'settled')::boolean, false) THEN v_count := v_count + 1; END IF;
  END LOOP;
  RETURN v_count;
END;
$$;
REVOKE ALL ON FUNCTION public.whot_sweep_disconnects() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whot_sweep_disconnects() TO service_role;

-- Install a server-side sweeper (one-minute cron cadence) when Supabase pg_cron is available.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'squadbet-whot-disconnect-sweeper';
    PERFORM cron.schedule('squadbet-whot-disconnect-sweeper', '* * * * *', 'select public.whot_sweep_disconnects();');
  ELSE
    RAISE NOTICE 'pg_cron is not enabled. Configure public.whot_sweep_disconnects() in Supabase Cron every minute.';
  END IF;
END;
$$;


COMMIT;


