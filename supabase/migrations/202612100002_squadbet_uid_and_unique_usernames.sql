-- SquadBet: permanent unique SquadBet UID + case-insensitive unique usernames.
-- REVIEW BEFORE RUNNING. Not applied to any database by the assistant.
--
-- DATABASE CHANGES (no wallet/ledger/match tables are touched; no money moves)
--   * profiles.squadbet_uid  (new column, format SB-XXXX-XXXX, unique, immutable)
--   * Trigger: new profiles get a UID automatically (random, retried on collision)
--   * Trigger: a UID can never be changed or removed once set (even by the user's
--     own UPDATE policy)
--   * Backfill: existing profiles that have no UID get one. Nothing else changes.
--   * Unique index on lower(btrim(username)) -> Emmy / emmy / EMMY are the same name.
--     SAFETY STOP: if existing usernames already collide ignoring case, this
--     migration aborts with the list of clashing names and changes NOTHING, so
--     no account is renamed or merged without your decision.
--   * Function is_username_available(text) -> boolean (only a yes/no, never data)
--   * Trigger: trims usernames and enforces 3-20 letters/numbers/underscore.
--
-- UIDs use gen_random_uuid() (cryptographically random) as the entropy source, an
-- alphabet without look-alike characters (no 0/O/1/I/L), ~40 bits per UID, and are
-- NOT derived from any sequential id.

BEGIN;

-- 1. Abort cleanly if case-insensitive duplicates already exist.
DO $$
DECLARE v_dupes text;
BEGIN
  SELECT string_agg(k || ' (' || c || ' accounts)', ', ') INTO v_dupes
  FROM (SELECT lower(btrim(username)) AS k, count(*) AS c
        FROM public.profiles GROUP BY 1 HAVING count(*) > 1) d;
  IF v_dupes IS NOT NULL THEN
    RAISE EXCEPTION 'Existing usernames collide ignoring case: %. Resolve these accounts manually, then rerun.', v_dupes;
  END IF;
END;
$$;

-- 2. UID column + generator.
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS squadbet_uid text;

CREATE OR REPLACE FUNCTION public.generate_squadbet_uid()
RETURNS text
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_alphabet constant text := 'BCDFGHJKMNPQRSTVWXYZ23456789'; -- 28 chars, no vowels (no accidental words)
  v_bytes bytea;
  v_code text := '';
  i int;
BEGIN
  v_bytes := decode(replace(gen_random_uuid()::text, '-', ''), 'hex');
  FOR i IN 0..7 LOOP
    v_code := v_code || substr(v_alphabet, (get_byte(v_bytes, i + 4) % 28) + 1, 1);
  END LOOP;
  RETURN 'SB-' || substr(v_code, 1, 4) || '-' || substr(v_code, 5, 4);
END;
$$;
REVOKE ALL ON FUNCTION public.generate_squadbet_uid() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.profiles_assign_uid_and_check_username()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_try int := 0;
BEGIN
  -- Username: trim + format. (Uniqueness is enforced by the unique index below.)
  NEW.username := btrim(NEW.username);
  IF NEW.username !~ '^[A-Za-z0-9_]{3,20}$' THEN
    RAISE EXCEPTION 'Username must be 3-20 characters using letters, numbers, or underscores.'
      USING ERRCODE = '22023';
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- Nobody chooses their own UID: any supplied value is replaced.
    LOOP
      NEW.squadbet_uid := public.generate_squadbet_uid();
      EXIT WHEN NOT EXISTS (SELECT 1 FROM public.profiles WHERE squadbet_uid = NEW.squadbet_uid);
      v_try := v_try + 1;
      IF v_try > 20 THEN RAISE EXCEPTION 'Could not generate a unique UID'; END IF;
    END LOOP;
  ELSE
    -- UPDATE: UID is permanent.
    IF OLD.squadbet_uid IS NOT NULL AND NEW.squadbet_uid IS DISTINCT FROM OLD.squadbet_uid THEN
      RAISE EXCEPTION 'SquadBet UID cannot be changed' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS profiles_assign_uid_and_check_username ON public.profiles;
CREATE TRIGGER profiles_assign_uid_and_check_username
BEFORE INSERT OR UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.profiles_assign_uid_and_check_username();

-- 3. Backfill existing users without a UID (the trigger above blocks changing an
--    existing UID but allows setting one that is NULL).
DO $$
DECLARE
  r record;
  v_uid text;
BEGIN
  FOR r IN SELECT id FROM public.profiles WHERE squadbet_uid IS NULL ORDER BY id LOOP
    LOOP
      v_uid := public.generate_squadbet_uid();
      EXIT WHEN NOT EXISTS (SELECT 1 FROM public.profiles WHERE squadbet_uid = v_uid);
    END LOOP;
    UPDATE public.profiles SET squadbet_uid = v_uid WHERE id = r.id;
  END LOOP;
END;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS profiles_squadbet_uid_key ON public.profiles (squadbet_uid);
ALTER TABLE public.profiles ALTER COLUMN squadbet_uid SET NOT NULL;

-- 4. Case-insensitive unique username (the real guarantee, race-proof).
CREATE UNIQUE INDEX IF NOT EXISTS profiles_username_lower_key
  ON public.profiles (lower(btrim(username)));

-- 5. Availability check: only returns true/false.
CREATE OR REPLACE FUNCTION public.is_username_available(p_username text, p_exclude_user uuid DEFAULT NULL)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE lower(btrim(username)) = lower(btrim(p_username))
      AND (p_exclude_user IS NULL OR id <> p_exclude_user)
  );
$$;
-- Called by the server API route (service role) only; the route rate-limits and
-- never exposes who owns a name.
REVOKE ALL ON FUNCTION public.is_username_available(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_username_available(text, uuid) TO service_role;

COMMIT;
