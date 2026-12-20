-- SquadBet: Correct the Whot deck to the approved 54-card composition.
--
-- Scope:
--   * Updates only public.whot_set_ready(uuid, uuid).
--   * Affects newly started Whot matches only.
--   * Preserves shuffle, dealing, opening discard, game-state creation,
--     readiness checks, and match-status handling.
--   * Does not modify active sessions, gameplay rules, wallet logic,
--     settlement, fees, timeout handling, or disconnect handling.
--
-- Safety:
--   * Exact-match checks prevent patching an unexpected function definition.
--   * Runtime deck assertions are added to whot_set_ready.
--   * The transaction rolls back if any check or function replacement fails.
--   * Safe to re-run: an already-corrected function is left unchanged.
--
-- REVIEW REQUIRED:
--   Do not execute against production until the complete SQL and impact
--   have been reviewed and the user explicitly approves execution.

BEGIN;

DO $migration$
DECLARE
    v_definition text;
    v_old text;
    v_new text;
    v_count integer;
    v_changed boolean := false;
    v_function_oid oid;
BEGIN
    v_function_oid := to_regprocedure('public.whot_set_ready(uuid,uuid)');

    IF v_function_oid IS NULL THEN
        RAISE EXCEPTION
            'public.whot_set_ready(uuid,uuid) was not found. No changes applied.';
    END IF;

    v_definition := pg_get_functiondef(v_function_oid);

    -- Normalize line endings so exact matching works with LF and CRLF.
    v_definition := replace(v_definition, E'\r\n', E'\n');

    -- Add the per-shape value array declaration, unless it already exists.
    v_old := '    v_value integer;';
    v_new := E'    v_value integer;\n    v_values integer[];';

    v_count := (
        length(v_definition) - length(replace(v_definition, v_old, ''))
    ) / length(v_old);

    IF position('    v_values integer[];' IN v_definition) > 0 THEN
    NULL; -- Declaration already exists; do not add it twice.
ELSIF v_count = 1 THEN
    v_definition := replace(v_definition, v_old, v_new);
    v_changed := true;
ELSE
        RAISE EXCEPTION
            'Could not safely locate the v_value declaration (matches: %). No changes applied.',
            v_count;
    END IF;

    -- Exact original 65-card deck-generation block from the live function.
    v_old := $old$    v_cards := '[]'::jsonb;

    FOREACH v_shape IN ARRAY ARRAY['Circle','Triangle','Cross','Square','Star']
    LOOP
        FOREACH v_value IN ARRAY ARRAY[1,2,3,4,5,7,8,10,11,12,13,14]
        LOOP
            v_id := v_id + 1;
            v_cards := v_cards || jsonb_build_array(
                jsonb_build_object(
                    'id', v_id,
                    'shape', v_shape,
                    'value', v_value
                )
            );
        END LOOP;
    END LOOP;

    FOR v_value IN 1..5 LOOP
        v_id := v_id + 1;
        v_cards := v_cards || jsonb_build_array(
            jsonb_build_object(
                'id', v_id,
                'shape', 'Whot',
                'value', 20
            )
        );
    END LOOP;$old$;

    v_old := replace(v_old, E'\r\n', E'\n');

    v_new := $new$    v_cards := '[]'::jsonb;

    FOREACH v_shape IN ARRAY ARRAY['Circle','Triangle','Cross','Square','Star']
    LOOP
        v_values := CASE
            WHEN v_shape IN ('Circle', 'Triangle')
                THEN ARRAY[1,2,3,4,5,7,8,10,11,12,13,14]
            WHEN v_shape IN ('Cross', 'Square')
                THEN ARRAY[1,2,3,5,7,10,11,13,14]
            WHEN v_shape = 'Star'
                THEN ARRAY[1,2,3,4,5,7,8]
        END;

        FOREACH v_value IN ARRAY v_values
        LOOP
            v_id := v_id + 1;
            v_cards := v_cards || jsonb_build_array(
                jsonb_build_object(
                    'id', v_id,
                    'shape', v_shape,
                    'value', v_value
                )
            );
        END LOOP;
    END LOOP;

    FOR v_value IN 1..5 LOOP
        v_id := v_id + 1;
        v_cards := v_cards || jsonb_build_array(
            jsonb_build_object(
                'id', v_id,
                'shape', 'Whot',
                'value', 20
            )
        );
    END LOOP;

    -- Validate every shape's exact approved composition.
    IF (
        SELECT array_agg((c->>'value')::integer ORDER BY (c->>'value')::integer)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Circle'
    ) IS DISTINCT FROM ARRAY[1,2,3,4,5,7,8,10,11,12,13,14]::integer[] THEN
        RAISE EXCEPTION 'Invalid Circle composition.';
    END IF;

    IF (
        SELECT array_agg((c->>'value')::integer ORDER BY (c->>'value')::integer)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Triangle'
    ) IS DISTINCT FROM ARRAY[1,2,3,4,5,7,8,10,11,12,13,14]::integer[] THEN
        RAISE EXCEPTION 'Invalid Triangle composition.';
    END IF;

    IF (
        SELECT array_agg((c->>'value')::integer ORDER BY (c->>'value')::integer)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Cross'
    ) IS DISTINCT FROM ARRAY[1,2,3,5,7,10,11,13,14]::integer[] THEN
        RAISE EXCEPTION 'Invalid Cross composition.';
    END IF;

    IF (
        SELECT array_agg((c->>'value')::integer ORDER BY (c->>'value')::integer)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Square'
    ) IS DISTINCT FROM ARRAY[1,2,3,5,7,10,11,13,14]::integer[] THEN
        RAISE EXCEPTION 'Invalid Square composition.';
    END IF;

    IF (
        SELECT array_agg((c->>'value')::integer ORDER BY (c->>'value')::integer)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Star'
    ) IS DISTINCT FROM ARRAY[1,2,3,4,5,7,8]::integer[] THEN
        RAISE EXCEPTION 'Invalid Star composition; Star cards must stop at 8.';
    END IF;

    IF (
        SELECT count(*)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Whot'
          AND c->>'value' = '20'
    ) <> 5
    OR (
        SELECT count(*)
        FROM jsonb_array_elements(v_cards) AS cards(c)
        WHERE c->>'shape' = 'Whot'
    ) <> 5 THEN
        RAISE EXCEPTION 'Deck must contain exactly five Whot 20 cards.';
    END IF;

    IF jsonb_array_length(v_cards) <> 54 THEN
        RAISE EXCEPTION
            'Whot deck must contain exactly 54 cards; generated %.',
            jsonb_array_length(v_cards);
    END IF;

    IF (
        SELECT count(DISTINCT (c->>'id')::integer)
        FROM jsonb_array_elements(v_cards) AS cards(c)
    ) <> 54 THEN
        RAISE EXCEPTION 'Whot deck must contain 54 unique card IDs.';
    END IF;$new$;

    v_new := replace(v_new, E'\r\n', E'\n');

    -- Apply the exact replacement, or safely recognize an already-patched
    -- function so re-running this script does not fail or rewrite it.
    v_count := (
        length(v_definition) - length(replace(v_definition, v_old, ''))
    ) / length(v_old);

    IF v_count = 1 THEN
        v_definition := replace(v_definition, v_old, v_new);
        v_changed := true;
    ELSIF v_count = 0
          AND position('v_values integer[];' IN v_definition) > 0
          AND position('Whot deck must contain exactly 54 cards' IN v_definition) > 0
          AND position('Invalid Star composition' IN v_definition) > 0 THEN
        RAISE NOTICE
            'whot_set_ready already contains the verified 54-card deck patch; no function change needed.';
    ELSE
        RAISE EXCEPTION
            'Expected exactly one original 65-card deck block, or a recognized 54-card patch. Found %. No changes applied.',
            v_count;
    END IF;

    IF v_changed THEN
        IF position('v_values integer[];' IN v_definition) = 0
           OR position('Invalid Star composition' IN v_definition) = 0
           OR position('Whot deck must contain exactly 54 cards' IN v_definition) = 0 THEN
            RAISE EXCEPTION
                'Final function-definition verification failed. No changes applied.';
        END IF;

        EXECUTE v_definition;

        RAISE NOTICE
            'Updated public.whot_set_ready(uuid,uuid) with the approved 54-card Whot deck.';
    END IF;
END;
$migration$;

COMMIT;

-- After approved execution, verify the installed function definition with:
-- SELECT pg_get_functiondef(
--     'public.whot_set_ready(uuid,uuid)'::regprocedure
-- );
