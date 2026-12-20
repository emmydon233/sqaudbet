-- SquadBet: Ludo is not ready. Stop NEW Ludo challenges at the database level.
-- REVIEW BEFORE RUNNING. Not applied to any database by the assistant.
--
-- NOT VALID means existing rows (including any old Ludo challenges/matches) are NOT
-- checked or changed; only new INSERTs/UPDATEs of the game column are checked.
-- Financial impact: none. No existing wallet, ledger, challenge or match row is modified.
-- (Acceptance of an already-pending Ludo challenge is refused by the updated
-- accept_challenge_and_reserve_stakes in 202612090001.)

BEGIN;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'challenges_ludo_coming_soon'
                 AND conrelid = 'public.challenges'::regclass) THEN
    ALTER TABLE public.challenges
      ADD CONSTRAINT challenges_ludo_coming_soon CHECK (game <> 'Ludo') NOT VALID;
  END IF;
END;
$$;

COMMIT;
