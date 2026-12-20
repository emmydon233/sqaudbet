-- SquadBet Whot: never recycle the discard pile into a new draw pile.
-- Automatically finish as soon as the final drawable card is removed.
-- PROPOSED ONLY; this migration has not been executed on production.

BEGIN;

DO $$
DECLARE
  v_def text;
  v_old text;
  v_new text;
BEGIN
  IF to_regprocedure('public.whot_apply_action(uuid,uuid,text,integer,text)') IS NULL
     OR to_regprocedure('public.whot_market_draw(uuid,uuid)') IS NULL
     OR to_regprocedure('public.whot_resolve_exhaustion(uuid,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'Required Whot action functions are missing. No changes applied.';
  END IF;

  -- A forced draw takes only the cards that remain. It does not manufacture a
  -- replacement deck; the empty-deck trigger below settles the match.
  v_def := replace(pg_get_functiondef('public.whot_apply_action(uuid,uuid,text,integer,text)'::regprocedure), E'\r\n', E'\n');
  v_old := $old$            IF jsonb_array_length(v_deck) = 0 THEN
                IF jsonb_array_length(v_discard) <= 1 THEN
                    RETURN jsonb_build_object('success', false, 'error', 'Not enough cards remain in the pile');
                END IF;

                v_top := v_discard->(jsonb_array_length(v_discard) - 1);

                SELECT COALESCE(jsonb_agg(card), '[]'::jsonb)
                INTO v_recycle
                FROM (
                    SELECT value AS card
                    FROM jsonb_array_elements(v_discard)
                    WITH ORDINALITY
                    WHERE ordinality < jsonb_array_length(v_discard)
                    ORDER BY random()
                ) recycled;

                v_deck := v_recycle;
                v_discard := jsonb_build_array(v_top);
            END IF;$old$;
  v_new := $new$            IF jsonb_array_length(v_deck) = 0 THEN
                EXIT;
            END IF;$new$;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected Whot forced-draw recycle block not found. No changes applied.';
  END IF;
  v_def := replace(v_def, v_old, v_new);
  EXECUTE v_def;

  -- A market request with no drawable cards is rejected; no discard reshuffle.
  v_def := replace(pg_get_functiondef('public.whot_market_draw(uuid,uuid)'::regprocedure), E'\r\n', E'\n');
  v_old := $old$    IF jsonb_array_length(v_deck) = 0 THEN
        IF jsonb_array_length(v_discard) <= 1 THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'No cards remain in the market'
            );
        END IF;

        v_top := v_discard->(jsonb_array_length(v_discard) - 1);

        SELECT COALESCE(jsonb_agg(card), '[]'::jsonb)
        INTO v_recycle
        FROM (
            SELECT value AS card
            FROM jsonb_array_elements(v_discard)
            WITH ORDINALITY
            WHERE ordinality < jsonb_array_length(v_discard)
            ORDER BY random()
        ) recycled;

        v_deck := v_recycle;
        v_discard := jsonb_build_array(v_top);
    END IF;$old$;
  v_new := $new$    IF jsonb_array_length(v_deck) = 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'No cards remain in the market');
    END IF;$new$;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected Whot market recycle block not found. No changes applied.';
  END IF;
  v_def := replace(v_def, v_old, v_new);
  EXECUTE v_def;

  -- The existing resolver already compares the highest individual card and
  -- calls the established settlement trigger. It must not wait for discard<=1.
  v_def := replace(pg_get_functiondef('public.whot_resolve_exhaustion(uuid,uuid,text)'::regprocedure), E'\r\n', E'\n');
  v_old := $old$    IF jsonb_array_length(
        COALESCE(v_state->'deck', '[]'::jsonb)
    ) > 0
    OR jsonb_array_length(
        COALESCE(v_state->'discard', '[]'::jsonb)
    ) > 1 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Cards can still be drawn'
        );
    END IF;$old$;
  v_new := $new$    IF jsonb_array_length(COALESCE(v_state->'deck', '[]'::jsonb)) > 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'Cards can still be drawn');
    END IF;$new$;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected Whot exhaustion guard not found. No changes applied.';
  END IF;
  v_def := replace(v_def, v_old, v_new);
  EXECUTE v_def;
END;
$$;

-- The trigger resolves an empty deck after the action's state update, even when
-- the last card was removed by a successful market draw or forced penalty draw.
CREATE OR REPLACE FUNCTION public.whot_auto_finish_empty_deck()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_state jsonb;
  v_p1_high bigint;
  v_p2_high bigint;
  v_winner uuid;
  v_message text;
BEGIN
  IF NEW.settlement_status <> 'pending'
   OR coalesce(NEW.game_state->>'status', 'playing') IN ('finished', 'completed', 'cancelled')
   OR coalesce((NEW.game_state->>'awaitingShape')::boolean, false)
OR CASE WHEN jsonb_typeof(OLD.game_state->'deck') = 'array' THEN jsonb_array_length(OLD.game_state->'deck') = 0 ELSE TRUE END
OR CASE WHEN jsonb_typeof(NEW.game_state->'deck') = 'array' THEN jsonb_array_length(NEW.game_state->'deck') <> 0 ELSE TRUE END
   OR jsonb_typeof(NEW.game_state->'player1Hand') IS DISTINCT FROM 'array'
   OR jsonb_typeof(NEW.game_state->'player2Hand') IS DISTINCT FROM 'array' THEN
  RETURN NEW;
END IF;

  SELECT coalesce(max(CASE WHEN (card->>'value') ~ '^-?[0-9]+$' THEN (card->>'value')::bigint END), -1)
    INTO v_p1_high
    FROM jsonb_array_elements(coalesce(NEW.game_state->'player1Hand', '[]'::jsonb)) AS x(card);
  SELECT coalesce(max(CASE WHEN (card->>'value') ~ '^-?[0-9]+$' THEN (card->>'value')::bigint END), -1)
    INTO v_p2_high
    FROM jsonb_array_elements(coalesce(NEW.game_state->'player2Hand', '[]'::jsonb)) AS x(card);

  IF v_p1_high > v_p2_high THEN
    v_winner := (SELECT player2_id FROM public.matches WHERE id = NEW.match_id);
    v_message := 'Cards exhausted! The player with the lower highest-numbered card wins.';
  ELSIF v_p2_high > v_p1_high THEN
    v_winner := (SELECT player1_id FROM public.matches WHERE id = NEW.match_id);
    v_message := 'Cards exhausted! The player with the lower highest-numbered card wins.';
  ELSE
    v_winner := NULL;
    v_message := 'Draw! Both players revealed equal highest-numbered cards. Stakes refunded.';
  END IF;

  v_state := jsonb_set(NEW.game_state, '{status}', '"finished"'::jsonb, true);
  v_state := jsonb_set(v_state, '{winnerId}', coalesce(to_jsonb(v_winner), 'null'::jsonb), true);
  v_state := jsonb_set(v_state, '{draw}', to_jsonb(v_winner IS NULL), true);
  v_state := jsonb_set(v_state, '{player1Score}', to_jsonb(v_p1_high), true);
  v_state := jsonb_set(v_state, '{player2Score}', to_jsonb(v_p2_high), true);
  v_state := jsonb_set(v_state, '{player1HighestCard}', to_jsonb(v_p1_high), true);
  v_state := jsonb_set(v_state, '{player2HighestCard}', to_jsonb(v_p2_high), true);
  v_state := jsonb_set(v_state, '{message}', to_jsonb(v_message), true);

  NEW.game_state := v_state;
  NEW.winner_id := v_winner;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS whot_auto_finish_empty_deck ON public.whot_game_sessions;
CREATE TRIGGER whot_auto_finish_empty_deck
BEFORE UPDATE OF game_state ON public.whot_game_sessions
FOR EACH ROW EXECUTE FUNCTION public.whot_auto_finish_empty_deck();

DO $$
BEGIN
  IF to_regprocedure('public.whot_settle_finished_game()') IS NULL THEN
    RAISE EXCEPTION 'Existing Whot settlement trigger function is missing. No changes applied.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid = 'public.whot_game_sessions'::regclass
      AND NOT tgisinternal
      AND tgfoid = 'public.whot_settle_finished_game()'::regprocedure
  ) THEN
    CREATE TRIGGER whot_settle_finished_game
    AFTER UPDATE OF game_state ON public.whot_game_sessions
    FOR EACH ROW EXECUTE FUNCTION public.whot_settle_finished_game();
  END IF;
END;
$$;

COMMIT;
