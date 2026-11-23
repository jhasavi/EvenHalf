-- ============================================================================
-- users.paired_with_id / paired_with_name are server-managed
--
-- Review finding (2026-11-22). Two problems with the same root cause:
--
-- 1. Unpairing left the partner's row pointing at you. The client cancelled
--    the pairing and then tried to clear BOTH users' paired_with_* columns,
--    but the "Users can update their own profile" policy only lets you write
--    your own row, so the partner's update matched zero rows, silently.
--    Result: the ex-partner could still read your users row (the "view their
--    partner's profile" policy is auth.uid() = paired_with_id: email, name),
--    and your daily digest kept listing their group tasks.
--
-- 2. The columns were client-writable, and get_daily_email_* trust them. A
--    client could point its own paired_with_id at any user id.
--
-- Fix:
--   * An AFTER UPDATE trigger on pairings clears both users' columns when an
--     active pairing stops being active. It is SECURITY DEFINER, so RLS does
--     not get in the way.
--   * A BEFORE INSERT/UPDATE trigger on users rejects client writes to the
--     two columns. current_user (not auth.role()) is checked, as in
--     guard_client_pairing_update: the sync_pairing_status trigger and the
--     RPCs run as the function owner and must keep working.
--   * Existing rows that point at a user they are not actively paired with
--     are cleaned up.
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.clear_pairing_state_on_end()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF OLD.status = 'active' AND NEW.status IS DISTINCT FROM 'active' THEN
    UPDATE public.users
    SET paired_with_id = NULL,
        paired_with_name = NULL
    WHERE id IN (NEW.requester_id, NEW.recipient_id)
      AND paired_with_id IN (NEW.requester_id, NEW.recipient_id);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_clear_pairing_state_on_end ON public.pairings;
CREATE TRIGGER trg_clear_pairing_state_on_end
  AFTER UPDATE ON public.pairings
  FOR EACH ROW
  EXECUTE FUNCTION public.clear_pairing_state_on_end();

CREATE OR REPLACE FUNCTION public.guard_pairing_columns()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.paired_with_id IS NOT NULL OR NEW.paired_with_name IS NOT NULL THEN
        RAISE EXCEPTION 'Pairing fields are managed by the server'
          USING ERRCODE = '42501';
      END IF;
    ELSIF NEW.paired_with_id IS DISTINCT FROM OLD.paired_with_id
       OR NEW.paired_with_name IS DISTINCT FROM OLD.paired_with_name THEN
      RAISE EXCEPTION 'Pairing fields are managed by the server'
        USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_pairing_columns ON public.users;
CREATE TRIGGER trg_guard_pairing_columns
  BEFORE INSERT OR UPDATE ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_pairing_columns();

-- Backfill: drop pointers that no active pairing backs up. The migration
-- runs as postgres, so the guard above lets it through.
UPDATE public.users u
SET paired_with_id = NULL,
    paired_with_name = NULL
WHERE (u.paired_with_id IS NOT NULL OR u.paired_with_name IS NOT NULL)
  AND NOT EXISTS (
    SELECT 1 FROM public.pairings p
    WHERE p.status = 'active'
      AND (
        (p.requester_id = u.id AND p.recipient_id = u.paired_with_id)
        OR (p.recipient_id = u.id AND p.requester_id = u.paired_with_id)
      )
  );

COMMIT;
