-- SPDX-License-Identifier: MIT
-- The first Google sign-in attached to an existing account becomes the account's
-- starting point: the password, second factor, sessions, other sign-ins and
-- pending changes recorded earlier are retired. The account id, its e-mail login
-- and all of its data stay. The person can set a password again through the
-- reset e-mail.
--
-- An external sign-in joins an existing account only by that account's own
-- verified address. The app never attaches one in any other way. An Apple
-- sign-in opens the account it belongs to or a new one; it neither joins an
-- existing account nor stands in for the first Google sign-in.
--
-- Nothing changes for accounts that never attach an external sign-in, or for a
-- sign-in that is already attached, whatever its address is by now: Auth
-- updates that row, it does not insert one.
-- Applying this migration does not read or change any existing account.
--
-- An ordinary sign-in depends on no Auth column name: the identity trigger fires
-- only for a new external sign-in, the user trigger only for a new password,
-- address or phone, and the check of sessions and browser codes stops at its own
-- table unless the account started within the last minute. If the check cannot
-- run inside that minute, no session is issued and nothing is half changed. One
-- exception: if Auth renames user_id in its table of sessions or of codes, that
-- table is no longer checked; no account can start then either, because the start
-- itself needs both columns and is refused whole. While the triggers exist, Auth
-- cannot change the type of the columns named in their conditions; the rollback
-- file removes everything here.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- When an account started. Auth ends a request after 10 seconds by default, so
-- one minute covers every request it accepted before that moment and leaves
-- room for a longer setting. Older rows mean nothing and are removed below.
CREATE TABLE private.account_starts (
  account_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  started_at timestamptz NOT NULL
);
ALTER TABLE private.account_starts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.account_starts FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION private.start_account_from_external_sign_in() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  account record;
  optional_table text;
  address text := lower(NEW.identity_data ->> 'email');
BEGIN
  -- Taken before the foreign key takes its own lock, so that two first sign-ins
  -- queue up. A repeated sign-in also locks its identity, then the account.
  PERFORM 1 FROM auth.identities AS i
    WHERE i.user_id = NEW.user_id ORDER BY i.id FOR UPDATE;
  SELECT coalesce(u.encrypted_password, '') <> '' AS has_password,
         lower(u.email) AS email INTO account
    FROM auth.users AS u WHERE u.id = NEW.user_id FOR UPDATE;

  -- A brand-new account has nothing recorded before this sign-in.
  IF NOT account.has_password
     AND NOT EXISTS (SELECT 1 FROM auth.sessions AS s WHERE s.user_id = NEW.user_id)
     AND NOT EXISTS (SELECT 1 FROM auth.identities AS i WHERE i.user_id = NEW.user_id) THEN
    RETURN NEW;
  END IF;

  IF NEW.provider = 'apple'
     OR (account.email = address) IS NOT TRUE
     OR coalesce(NEW.identity_data ->> 'email_verified', 'false') <> 'true' THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'external_sign_in_address_not_accepted';
  END IF;

  -- The account already started with this address.
  IF EXISTS (
    SELECT 1 FROM auth.identities AS i
     WHERE i.user_id = NEW.user_id AND i.provider NOT IN ('email', 'phone', 'apple')
       AND i.email = address AND i.identity_data ->> 'email_verified' = 'true'
  ) THEN
    RETURN NEW;
  END IF;

  UPDATE auth.users SET
    encrypted_password = NULL,
    recovery_token = '',
    email_change = '',
    email_change_token_current = '',
    email_change_token_new = '',
    email_change_confirm_status = 0,
    phone = NULL,
    phone_confirmed_at = NULL,
    phone_change = '',
    phone_change_token = ''
  WHERE id = NEW.user_id;
  DELETE FROM auth.one_time_tokens WHERE user_id = NEW.user_id;
  -- Its challenges and recovery codes follow by cascade.
  DELETE FROM auth.mfa_factors WHERE user_id = NEW.user_id;
  -- Off by default in Auth, and an older version has no such tables.
  FOREACH optional_table IN ARRAY ARRAY[
    'webauthn_credentials', 'oauth_authorizations', 'oauth_consents'] LOOP
    IF to_regclass('auth.' || optional_table) IS NOT NULL THEN
      EXECUTE format('DELETE FROM auth.%I WHERE user_id = $1', optional_table)
        USING NEW.user_id;
    END IF;
  END LOOP;
  -- None of the sign-ins that are left here started the account.
  DELETE FROM auth.identities WHERE user_id = NEW.user_id AND provider <> 'email';
  -- The browser sign-in in progress has no user_id yet, so it is not touched.
  DELETE FROM auth.flow_state WHERE user_id = NEW.user_id;
  -- Refresh tokens follow by cascade. Auth issues the new session afterwards.
  DELETE FROM auth.sessions WHERE user_id = NEW.user_id;

  DELETE FROM private.account_starts WHERE account_id IN (
    SELECT s.account_id FROM private.account_starts AS s
     WHERE s.started_at < clock_timestamp() - interval '1 minute'
     FOR UPDATE SKIP LOCKED);
  INSERT INTO private.account_starts VALUES (NEW.user_id, clock_timestamp())
    ON CONFLICT (account_id) DO UPDATE SET started_at = excluded.started_at;
  RAISE LOG 'external_sign_in_started_account';
  RETURN NEW;
END $$;

-- For that first minute the account takes no new password, address or phone:
-- such a request may have been accepted before the account started.
CREATE FUNCTION private.keep_started_account() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM private.account_starts AS s
              WHERE s.account_id = NEW.id
                AND s.started_at > clock_timestamp() - interval '1 minute') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'account_just_started';
  END IF;
  RETURN NEW;
END $$;

-- In the same minute only a sign-in that is attached now gets a session or, in
-- a browser, the code for one: a code lives longer than the minute. The early
-- return is a statement of its own on purpose: the one below it is not even
-- planned at any other time, whatever Auth's columns are called.
CREATE FUNCTION private.require_attached_sign_in() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  account uuid := to_jsonb(NEW) ->> 'user_id';
BEGIN
  -- Waits for a start in progress. A session's foreign key has done it already.
  PERFORM 1 FROM auth.users AS u WHERE u.id = account FOR KEY SHARE;
  IF NOT EXISTS (SELECT 1 FROM private.account_starts AS s
                  WHERE s.account_id = account
                    AND s.started_at > clock_timestamp() - interval '1 minute') THEN
    RETURN NEW;
  END IF;
  -- Auth writes the identity in the transaction that opens the session or issues
  -- the code. The start removed every earlier code, so a session that used one up
  -- belongs to a sign-in that passed this check or to a letter that was sent to
  -- the account's own address.
  IF (TG_TABLE_NAME = 'sessions'
      AND current_setting('private.used_code_of', true) = account::text)
     OR EXISTS (SELECT 1 FROM auth.identities AS i
                 WHERE i.user_id = account AND i.xmin = pg_current_xact_id()::xid) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'account_just_started';
END $$;

-- Whose code this transaction has used up. Forgotten when the transaction ends.
CREATE FUNCTION private.note_used_code() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM set_config('private.used_code_of', coalesce(to_jsonb(OLD) ->> 'user_id', ''), true);
  RETURN NULL;
END $$;

REVOKE ALL ON FUNCTION
  private.start_account_from_external_sign_in(), private.keep_started_account(),
  private.require_attached_sign_in(), private.note_used_code()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER start_account_from_external_sign_in
  BEFORE INSERT ON auth.identities
  FOR EACH ROW WHEN (NEW.provider NOT IN ('email', 'phone'))
  EXECUTE FUNCTION private.start_account_from_external_sign_in();
CREATE TRIGGER keep_started_account
  BEFORE UPDATE OF encrypted_password, email, email_change, phone, phone_change ON auth.users
  FOR EACH ROW WHEN (
    coalesce(NEW.encrypted_password, '') NOT IN ('', coalesce(OLD.encrypted_password, ''))
    OR coalesce(NEW.email, '') NOT IN ('', coalesce(OLD.email, ''))
    OR coalesce(NEW.email_change, '') NOT IN ('', coalesce(OLD.email_change, ''))
    OR coalesce(NEW.phone, '') NOT IN ('', coalesce(OLD.phone, ''))
    OR coalesce(NEW.phone_change, '') NOT IN ('', coalesce(OLD.phone_change, '')))
  EXECUTE FUNCTION private.keep_started_account();
-- At the end of the transaction: Auth uses a code up after it opens the session.
CREATE CONSTRAINT TRIGGER require_attached_sign_in
  AFTER INSERT ON auth.sessions DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION private.require_attached_sign_in();
CREATE TRIGGER note_used_code
  AFTER DELETE ON auth.flow_state
  FOR EACH ROW EXECUTE FUNCTION private.note_used_code();
CREATE TRIGGER require_attached_sign_in
  BEFORE UPDATE OF user_id ON auth.flow_state
  FOR EACH ROW WHEN (OLD.user_id IS NULL AND NEW.user_id IS NOT NULL)
  EXECUTE FUNCTION private.require_attached_sign_in();

COMMIT;
