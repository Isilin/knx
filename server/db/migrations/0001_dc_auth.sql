-- Sign-in through dc-auth (https://dc-auth.isilinbn.fr), the identity service
-- shared by the Dreadcast tools.
--
-- 1. auth.users carries the dc-auth identity: `subject` (the OIDC sub, stable
--    across apps) and `dreadcast_id` (the 5-digit character id, the account's
--    username). A row may exist before its first sign-in with `subject` still
--    null (the migrated admin, an admin granted ahead): the first sign-in with
--    that dreadcast_id claims it.
-- 2. private.session: the sessions of @isilin/dc-auth-client (pgSessionStore),
--    read by the server's own role only.
-- 3. Passwords now live in dc-auth: the "change your temporary password" step
--    is gone. must_change_password stays (five market functions still read
--    it) but is always false.

ALTER TABLE auth.users
  ADD COLUMN subject TEXT UNIQUE,
  ADD COLUMN dreadcast_id TEXT UNIQUE CHECK (dreadcast_id ~ '^[0-9]{5}$'),
  ADD COLUMN name TEXT,
  ADD COLUMN last_sign_in_at TIMESTAMPTZ;

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC;

-- The table of sessionTableSql() from @isilin/dc-auth-client/pg, with user_id
-- declared as a uuid referencing auth.users (the package allows it).
CREATE TABLE private.session (
  token_hash TEXT PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  subject TEXT NOT NULL,
  id_token TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  expires_at TIMESTAMPTZ NOT NULL,
  last_seen_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX session_subject_idx ON private.session (subject);
CREATE INDEX session_expires_at_idx ON private.session (expires_at);
CREATE INDEX session_user_id_idx ON private.session (user_id);
REVOKE ALL ON private.session FROM PUBLIC, anon, authenticated;

ALTER TABLE public.investor_accounts ALTER COLUMN must_change_password SET DEFAULT false;
UPDATE public.investor_accounts SET must_change_password = false WHERE must_change_password;
DROP FUNCTION public.mark_password_changed();
