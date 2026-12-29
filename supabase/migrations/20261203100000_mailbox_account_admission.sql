-- SPDX-License-Identifier: MIT
BEGIN;
SET LOCAL lock_timeout = '5s';

-- A relay binding is never reused. Each exact endpoint has one immutable origin.
-- No foreign keys to auth: a deleted session/account must never erase the fence.
CREATE TABLE private.mailbox_account_admissions (
  binding text NOT NULL CHECK (binding ~ '^gw-[A-Za-z0-9_-]{1,80}$'),
  endpoint text NOT NULL CHECK (endpoint ~ '^[0-9a-f]{32}$'),
  sign_key text NOT NULL CHECK (sign_key ~ '^[0-9a-f]{64}$'),
  root_key text NOT NULL CHECK (root_key ~ '^[0-9a-f]{64}$'),
  is_root boolean NOT NULL,
  account_id uuid NOT NULL,
  session_id uuid NOT NULL,
  revoked boolean NOT NULL DEFAULT false,
  PRIMARY KEY (binding,endpoint)
);
CREATE UNIQUE INDEX mailbox_account_single_root
  ON private.mailbox_account_admissions(binding) WHERE is_root;
CREATE INDEX mailbox_account_admissions_account ON private.mailbox_account_admissions(account_id);
CREATE INDEX mailbox_account_admissions_session ON private.mailbox_account_admissions(session_id);

ALTER TABLE private.mailbox_account_admissions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.mailbox_account_admissions FROM PUBLIC, anon, authenticated, service_role;
-- Only the hosted relay submits these parameters, after verifying the exact
-- endpoint signature and the bearer. Serialize with the existing device RPC,
-- global sign-out, and account deletion using the same account row.
CREATE FUNCTION public.register_mailbox_account_admission(
  p_binding text, p_endpoint text, p_sign_key text, p_root_key text,
  p_is_root boolean, p_account uuid, p_session uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM 1 FROM auth.users WHERE id = p_account FOR UPDATE;
  IF NOT FOUND OR EXISTS (
    SELECT 1 FROM public.cloud_account_tombstones WHERE account_id = p_account
  ) THEN RETURN false; END IF;
  PERFORM 1 FROM auth.sessions
    WHERE id = p_session AND user_id = p_account
      FOR SHARE;
  IF NOT FOUND OR NOT EXISTS (
    SELECT 1 FROM auth.sessions WHERE id = p_session AND user_id = p_account
      AND (not_after IS NULL OR not_after > clock_timestamp())
  ) THEN RETURN false; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('mailbox-account-binding:' || p_binding, 0));
  IF EXISTS (SELECT 1 FROM private.mailbox_account_admissions a
    WHERE a.binding = p_binding AND
      (a.account_id <> p_account OR a.root_key <> p_root_key)
  ) THEN RETURN false; END IF;
  INSERT INTO private.mailbox_account_admissions
    (binding, endpoint, sign_key, root_key, is_root, account_id, session_id)
    VALUES (p_binding, p_endpoint, p_sign_key, p_root_key, p_is_root, p_account, p_session)
    ON CONFLICT DO NOTHING;
  -- Retry is limited to the exact original admission, never a new session or key.
  RETURN EXISTS (SELECT 1 FROM private.mailbox_account_admissions a
    WHERE a.binding = p_binding AND a.endpoint = p_endpoint AND a.sign_key = p_sign_key
      AND a.root_key = p_root_key AND a.is_root = p_is_root AND a.account_id = p_account
      AND a.session_id = p_session AND NOT a.revoked);
END $$;

-- Existing sign_out_own_device deletes only the server-resolved target sessions.
-- The same deletion also fences subsequent GoTrue local logout and session cleanup.
CREATE FUNCTION private.revoke_mailbox_auth_session() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM 1 FROM private.mailbox_account_admissions
    WHERE session_id = OLD.id AND account_id = OLD.user_id AND NOT revoked
    ORDER BY binding, endpoint FOR UPDATE;
  UPDATE private.mailbox_account_admissions SET revoked = true
    WHERE session_id = OLD.id AND account_id = OLD.user_id AND NOT revoked;
  RETURN OLD;
END $$;
CREATE TRIGGER revoke_mailbox_auth_session AFTER DELETE ON auth.sessions
  FOR EACH ROW EXECUTE FUNCTION private.revoke_mailbox_auth_session();


-- Lock exact Auth rows before checking revocation. Auth logout takes a
-- conflicting lock when deleting or updating a session. A held check thus
-- linearizes session issuance, and the relay checks again on first use.
CREATE FUNCTION public.check_mailbox_auth_admission(
  p_binding text, p_endpoints text[], p_account uuid, p_session uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  pin record;
BEGIN
  IF p_endpoints IS NULL OR cardinality(p_endpoints) > 32
      OR (cardinality(p_endpoints) = 0 AND p_session IS NULL)
      OR ((p_account IS NULL) <> (p_session IS NULL)) THEN RETURN false; END IF;
  FOR pin IN
    SELECT a.account_id, a.session_id FROM private.mailbox_account_admissions a
    WHERE a.binding = p_binding AND a.endpoint = ANY(p_endpoints)
    UNION
    SELECT p_account, p_session WHERE p_session IS NOT NULL
    ORDER BY session_id, account_id
  LOOP
    IF cardinality(p_endpoints) > 1 THEN
      -- A native global delete may visit multiple sessions in a different
      -- order. Retry the relay request instead of creating a lock cycle.
      PERFORM 1 FROM auth.sessions WHERE id = pin.session_id AND user_id = pin.account_id FOR SHARE NOWAIT;
    ELSE
      PERFORM 1 FROM auth.sessions WHERE id = pin.session_id AND user_id = pin.account_id FOR SHARE;
    END IF;
    IF NOT FOUND OR EXISTS (
      SELECT 1 FROM public.cloud_account_tombstones WHERE account_id = pin.account_id
    ) OR NOT EXISTS (
      SELECT 1 FROM auth.sessions WHERE id = pin.session_id AND user_id = pin.account_id
        AND (not_after IS NULL OR not_after > clock_timestamp())
    ) THEN RETURN false; END IF;
  END LOOP;
  RETURN NOT EXISTS (
    SELECT 1 FROM unnest(p_endpoints) AS required(endpoint)
    WHERE NOT EXISTS (
      SELECT 1 FROM private.mailbox_account_admissions a WHERE a.binding = p_binding
        AND a.endpoint = required.endpoint AND NOT a.revoked
    )
  );
END $$;

REVOKE ALL ON FUNCTION private.revoke_mailbox_auth_session(),
  public.register_mailbox_account_admission(text,text,text,text,boolean,uuid,uuid),
  public.check_mailbox_auth_admission(text,text[],uuid,uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.register_mailbox_account_admission(text,text,text,text,boolean,uuid,uuid),
  public.check_mailbox_auth_admission(text,text[],uuid,uuid) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
