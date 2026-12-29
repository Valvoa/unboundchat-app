-- SPDX-License-Identifier: MIT
-- Service authority only. No auth.users FK, content, labels or E2E secrets.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE TABLE public.cloud_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_hash text UNIQUE,
  plan text NOT NULL DEFAULT 'free' CHECK (plan IN ('free','personal','family','legacy_pro')),
  paid_until bigint NOT NULL DEFAULT 0 CHECK (paid_until >= 0),
  revoked_at bigint NOT NULL DEFAULT 0 CHECK (revoked_at >= 0),
  grant_version bigint NOT NULL DEFAULT 1 CHECK (grant_version > 0),
  observed_ms bigint NOT NULL DEFAULT 0,
  event_id_hash text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.cloud_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  family_id uuid NOT NULL REFERENCES public.cloud_subscriptions(id),
  is_owner boolean NOT NULL DEFAULT false,
  revoked boolean NOT NULL DEFAULT false
);
CREATE UNIQUE INDEX cloud_one_owner ON public.cloud_members(family_id) WHERE is_owner;
CREATE TABLE public.cloud_devices (
  device_key text PRIMARY KEY CHECK (device_key ~ '^[A-Za-z0-9_-]{43}$'),
  member_id uuid NOT NULL REFERENCES public.cloud_members(id),
  revoked boolean NOT NULL DEFAULT false
);
CREATE TABLE public.cloud_invites (
  token_hash text PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  family_id uuid NOT NULL REFERENCES public.cloud_subscriptions(id),
  -- NULL creates a member; otherwise adds a device to that member only.
  member_id uuid REFERENCES public.cloud_members(id),
  issuer_key text NOT NULL REFERENCES public.cloud_devices(device_key),
  expires_at timestamptz NOT NULL,
  consumed boolean NOT NULL DEFAULT false,
  cancelled boolean NOT NULL DEFAULT false
);
CREATE TABLE public.cloud_challenges (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  device_key text NOT NULL CHECK (device_key ~ '^[A-Za-z0-9_-]{43}$'),
  action text NOT NULL CHECK (action IN ('enroll','purchase','invite','join','revoke_member','revoke_device','cancel_invite','grant')),
  data jsonb NOT NULL,
  message text NOT NULL,
  expires_at timestamptz NOT NULL DEFAULT now() + interval '2 minutes'
);
CREATE INDEX cloud_challenge_expiry ON public.cloud_challenges(expires_at);
CREATE TABLE public.cloud_purchase_requests (
  verification_id text PRIMARY KEY,
  device_key text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  family_id uuid REFERENCES public.cloud_subscriptions(id)
);
CREATE TABLE public.cloud_webhook_events (
  event_hash text PRIMARY KEY,
  family_id uuid NOT NULL REFERENCES public.cloud_subscriptions(id),
  observed_ms bigint NOT NULL
);
-- A first SDK purchase arrives before a device has submitted receipt proof.
-- Retain the verified billing fact, but grant nothing until RC transfers that
-- purchase to a backend-created verification identity bound to a device key.
CREATE TABLE public.cloud_purchase_identities (
  identity_hash text NOT NULL CHECK (identity_hash ~ '^[0-9a-f]{64}$'),
  family_id uuid NOT NULL REFERENCES public.cloud_subscriptions(id),
  PRIMARY KEY(identity_hash,family_id)
);

ALTER TABLE public.cloud_subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_invites ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_purchase_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cloud_purchase_identities ENABLE ROW LEVEL SECURITY;
-- Stronger than a live-session check: app roles never access these ledgers,
-- even if a later permissive policy or grant is added by mistake.
CREATE POLICY live_device_session ON public.cloud_subscriptions AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_members AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_devices AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_invites AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_challenges AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_purchase_requests AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_webhook_events AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
CREATE POLICY live_device_session ON public.cloud_purchase_identities AS RESTRICTIVE TO anon, authenticated USING(false) WITH CHECK(false);
-- All access is through device-proof edge handlers using service_role.
REVOKE ALL ON public.cloud_subscriptions, public.cloud_members,
  public.cloud_devices, public.cloud_invites, public.cloud_challenges,
  public.cloud_purchase_requests, public.cloud_webhook_events,
  public.cloud_purchase_identities FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.cloud_subscriptions, public.cloud_members,
  public.cloud_devices, public.cloud_invites, public.cloud_challenges,
  public.cloud_purchase_requests, public.cloud_webhook_events,
  public.cloud_purchase_identities TO service_role;

CREATE FUNCTION public.cloud_create_challenge(p_key text, p_action text, p_data jsonb, p_payload text, p_nonce text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE cid uuid := gen_random_uuid(); msg text;
BEGIN
  -- Serialize per key and bound live challenges, including anonymous callers.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_key, 10));
  DELETE FROM cloud_challenges WHERE expires_at <= now();
  IF (SELECT count(*) FROM cloud_challenges WHERE device_key=p_key) >= 5 OR
     (SELECT count(*) FROM cloud_challenges) >= 100000 THEN
    RAISE EXCEPTION 'cloud_challenge_limit';
  END IF;
  msg := 'unbound-cloud.challenge.v1' || chr(10) || cid || chr(10) || p_nonce || chr(10) || p_action || chr(10) || p_key || chr(10) || p_payload;
  INSERT INTO cloud_challenges(id,device_key,action,data,message)
    VALUES(cid,p_key,p_action,p_data,msg);
  RETURN jsonb_build_object('challenge_id',cid,'message',msg);
END $$;

-- Called ONLY after the edge verified the stored message's device signature.
-- Deleting the challenge and mutation share a transaction: no replay window.
CREATE FUNCTION public.cloud_consume_operation(p_challenge uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE c cloud_challenges; d cloud_devices; m cloud_members;
  s cloud_subscriptions; i cloud_invites; target cloud_members;
  n int; max_members int; max_devices int; member uuid; fid uuid;
  verification text; result jsonb;
BEGIN
  DELETE FROM cloud_challenges WHERE id=p_challenge AND expires_at>now() RETURNING * INTO c;
  IF NOT FOUND THEN RAISE EXCEPTION 'cloud_challenge_expired'; END IF;
  -- Global key lock first, then subscription lock, always in that order.
  PERFORM pg_advisory_xact_lock(hashtextextended(c.device_key, 11));
  SELECT * INTO d FROM cloud_devices WHERE device_key=c.device_key;
  IF c.action='enroll' AND d.device_key IS NULL THEN
    INSERT INTO cloud_subscriptions DEFAULT VALUES RETURNING id INTO fid;
    INSERT INTO cloud_members(family_id,is_owner) VALUES(fid,true) RETURNING id INTO member;
    INSERT INTO cloud_devices VALUES(c.device_key,member,false);
  ELSIF c.action='purchase' THEN
    -- An opaque server id binds the receipt upload + subsequent RC webhook
    -- to this device. A submitted RevenueCat app-user-id is never authority.
    IF (SELECT count(*) FROM cloud_purchase_requests WHERE device_key=c.device_key AND created_at>now()-interval '10 minutes')>=5 THEN
      RAISE EXCEPTION 'cloud_purchase_limit';
    END IF;
    verification := '$RCAnonymousID:' || replace(gen_random_uuid()::text,'-','');
    INSERT INTO cloud_purchase_requests(verification_id,device_key) VALUES(verification,c.device_key);
    RETURN jsonb_build_object('verification_id',verification,'status','pending');
  ELSIF c.action='join' THEN
    SELECT * INTO i FROM cloud_invites WHERE token_hash=c.data->>'token_hash';
    IF NOT FOUND THEN RAISE EXCEPTION 'cloud_invite_invalid'; END IF;
    SELECT * INTO s FROM cloud_subscriptions WHERE id=i.family_id FOR UPDATE;
    SELECT * INTO i FROM cloud_invites WHERE token_hash=c.data->>'token_hash' FOR UPDATE;
    IF i.consumed OR i.cancelled OR i.expires_at<=now() THEN RAISE EXCEPTION 'cloud_invite_invalid'; END IF;
    max_devices := CASE WHEN s.plan<>'free' AND s.revoked_at=0 AND s.paid_until+604800>extract(epoch FROM now()) THEN 10 ELSE 2 END;
    IF i.member_id IS NULL AND max_devices=2 THEN RAISE EXCEPTION 'cloud_plan_inactive'; END IF;
    IF d.device_key IS NOT NULL THEN RAISE EXCEPTION 'cloud_device_already_bound'; END IF;
    max_members := CASE WHEN s.plan IN ('family','legacy_pro') THEN 6 ELSE 1 END;
    IF i.member_id IS NULL THEN
      SELECT count(*) INTO n FROM cloud_members WHERE family_id=s.id AND NOT revoked;
      IF n>=max_members THEN RAISE EXCEPTION 'cloud_member_limit'; END IF;
      INSERT INTO cloud_members(family_id) VALUES(s.id) RETURNING id INTO member;
    ELSE
      SELECT * INTO target FROM cloud_members WHERE id=i.member_id AND family_id=s.id AND NOT revoked;
      IF NOT FOUND THEN RAISE EXCEPTION 'cloud_member_revoked'; END IF;
      member := target.id;
    END IF;
    SELECT count(*) INTO n FROM cloud_devices WHERE member_id=member AND NOT revoked;
    IF n>=max_devices THEN RAISE EXCEPTION 'cloud_device_limit'; END IF;
    INSERT INTO cloud_devices VALUES(c.device_key,member,false);
    UPDATE cloud_invites SET consumed=true WHERE token_hash=i.token_hash;
  ELSIF c.action<>'enroll' THEN
    IF d.device_key IS NULL OR d.revoked THEN RAISE EXCEPTION 'cloud_device_revoked'; END IF;
    SELECT * INTO m FROM cloud_members WHERE id=d.member_id;
    SELECT * INTO s FROM cloud_subscriptions WHERE id=m.family_id FOR UPDATE;
    -- Re-read after waiting for a simultaneous revoke.
    SELECT * INTO m FROM cloud_members WHERE id=d.member_id;
    SELECT * INTO d FROM cloud_devices WHERE device_key=c.device_key;
    IF m.revoked OR d.revoked THEN RAISE EXCEPTION 'cloud_member_revoked'; END IF;
    IF c.action='invite' THEN
      member := NULLIF(c.data->>'member_id','')::uuid;
      IF member IS NULL AND (s.plan='free' OR s.revoked_at>0 OR s.paid_until+604800<=extract(epoch FROM now())) THEN RAISE EXCEPTION 'cloud_plan_inactive'; END IF;
      IF member IS NULL AND NOT m.is_owner THEN RAISE EXCEPTION 'cloud_owner_required'; END IF;
      IF member IS NOT NULL AND member<>m.id THEN RAISE EXCEPTION 'cloud_member_scope'; END IF;
      INSERT INTO cloud_invites(token_hash,family_id,member_id,issuer_key,expires_at)
        VALUES(c.data->>'token_hash',s.id,member,c.device_key,now()+interval '10 minutes');
      RETURN jsonb_build_object('status','ok','expires_in',600);
    ELSIF c.action='cancel_invite' THEN
      UPDATE cloud_invites SET cancelled=true WHERE token_hash=c.data->>'token_hash' AND family_id=s.id AND (m.is_owner OR member_id=m.id);
      IF NOT FOUND THEN RAISE EXCEPTION 'cloud_invite_invalid'; END IF;
    ELSIF c.action='revoke_member' THEN
      IF NOT m.is_owner THEN RAISE EXCEPTION 'cloud_owner_required'; END IF;
      UPDATE cloud_members SET revoked=true WHERE id=(c.data->>'member_id')::uuid AND family_id=s.id AND NOT is_owner;
      IF NOT FOUND THEN RAISE EXCEPTION 'cloud_member_scope'; END IF;
      UPDATE cloud_invites SET cancelled=true WHERE family_id=s.id;
      UPDATE cloud_subscriptions SET grant_version=grant_version+1 WHERE id=s.id;
    ELSIF c.action='revoke_device' THEN
      UPDATE cloud_devices SET revoked=true WHERE device_key=c.data->>'device_key' AND member_id IN
        (SELECT id FROM cloud_members WHERE family_id=s.id AND (m.is_owner OR id=m.id));
      IF NOT FOUND THEN RAISE EXCEPTION 'cloud_member_scope'; END IF;
      UPDATE cloud_invites SET cancelled=true WHERE family_id=s.id AND issuer_key=c.data->>'device_key';
      UPDATE cloud_subscriptions SET grant_version=grant_version+1 WHERE id=s.id;
    ELSIF c.action<>'grant' THEN RAISE EXCEPTION 'cloud_action_invalid';
    END IF;
  END IF;
  SELECT * INTO d FROM cloud_devices WHERE device_key=c.device_key;
  SELECT * INTO m FROM cloud_members WHERE id=d.member_id;
  SELECT * INTO s FROM cloud_subscriptions WHERE id=m.family_id;
  IF d.revoked OR m.revoked THEN RETURN jsonb_build_object('status','revoked'); END IF;
  result := jsonb_build_object('family_id',s.id,'member_id',m.id,'device_key',d.device_key,
    'grant_version',s.grant_version,'plan',s.plan,'paid_until',s.paid_until,'revoked_at',s.revoked_at);
  RETURN result;
END $$;

-- Input comes only from the authenticated, allowlisted production webhook.
-- Store transaction identity and event ids are SHA-256 hashes, not raw receipts.
CREATE FUNCTION public.cloud_apply_billing(p jsonb)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE s cloud_subscriptions; request cloud_purchase_requests;
  owner_id uuid; prior cloud_devices; prior_plan text; now_sec bigint := floor(extract(epoch FROM now()));
BEGIN
  -- Match device operations' key-before-subscription lock order. A restore
  -- must not move a device while an operation uses its former member scope.
  SELECT * INTO request FROM cloud_purchase_requests WHERE verification_id=p->>'verification_id';
  IF request.verification_id IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(request.device_key, 11));
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p->>'purchase_hash', 12));
  SELECT * INTO s FROM cloud_subscriptions WHERE purchase_hash=p->>'purchase_hash' FOR UPDATE;
  IF EXISTS(SELECT 1 FROM cloud_webhook_events WHERE event_hash=p->>'event_hash') THEN RETURN 'duplicate'; END IF;
  IF s.id IS NOT NULL AND (p->>'observed_ms')::bigint<=s.observed_ms THEN RETURN 'stale'; END IF;
  SELECT * INTO request FROM cloud_purchase_requests WHERE verification_id=p->>'verification_id' FOR UPDATE;
  IF s.id IS NULL THEN
    -- This is a verified billing fact only; no device is admitted by it.
    INSERT INTO cloud_subscriptions(purchase_hash) VALUES(p->>'purchase_hash') RETURNING * INTO s;
    INSERT INTO cloud_members(family_id,is_owner) VALUES(s.id,true) RETURNING id INTO owner_id;
  ELSE
    SELECT id INTO owner_id FROM cloud_members WHERE family_id=s.id AND is_owner;
  END IF;
  INSERT INTO cloud_purchase_identities(identity_hash,family_id)
    VALUES(p->>'identity_hash',s.id) ON CONFLICT DO NOTHING;
  IF request.verification_id IS NOT NULL AND request.family_id IS NULL AND request.created_at>=now()-interval '10 minutes' THEN
    -- Restoring the store purchase recovers billing membership, never E2E keys.
    -- Do not steal a device from an existing paid family.
    SELECT * INTO prior FROM cloud_devices WHERE device_key=request.device_key FOR UPDATE;
    IF prior.device_key IS NOT NULL THEN
      SELECT cs.plan INTO prior_plan FROM cloud_subscriptions cs JOIN cloud_members cm ON cm.family_id=cs.id WHERE cm.id=prior.member_id;
      IF prior.member_id<>owner_id AND prior_plan<>'free' THEN RAISE EXCEPTION 'cloud_device_already_bound'; END IF;
    END IF;
    IF NOT EXISTS(SELECT 1 FROM cloud_devices WHERE device_key=request.device_key AND member_id=owner_id AND NOT revoked) AND
      (SELECT count(*) FROM cloud_devices WHERE member_id=owner_id AND NOT revoked)>=10 THEN RAISE EXCEPTION 'cloud_device_limit'; END IF;
    INSERT INTO cloud_devices VALUES(request.device_key,owner_id,false)
      ON CONFLICT(device_key) DO UPDATE SET member_id=owner_id,revoked=false;
    UPDATE cloud_purchase_requests SET family_id=s.id WHERE verification_id=request.verification_id;
  END IF;
  UPDATE cloud_subscriptions SET
    plan=CASE WHEN coalesce((p->>'transfer_only')::boolean,false) THEN plan ELSE p->>'plan' END,
    paid_until=CASE WHEN coalesce((p->>'transfer_only')::boolean,false) THEN paid_until ELSE (p->>'paid_until')::bigint END,
    revoked_at=CASE WHEN coalesce((p->>'transfer_only')::boolean,false) THEN revoked_at
      WHEN (p->>'revoked')::boolean THEN CASE WHEN revoked_at=0 THEN least(now_sec,(p->>'observed_ms')::bigint/1000) ELSE revoked_at END
      WHEN revoked_at>0 AND NOT coalesce((p->>'reactivate')::boolean,false) THEN revoked_at ELSE 0 END,
    grant_version=grant_version+1, observed_ms=(p->>'observed_ms')::bigint,event_id_hash=p->>'event_hash'
    WHERE id=s.id;
  INSERT INTO cloud_webhook_events VALUES(p->>'event_hash',s.id,(p->>'observed_ms')::bigint);
  -- A store-confirmed switch to Personal has one service member. This does
  -- not revoke profile/content access or erase any member's retained archive.
  IF p->>'plan'='personal' AND NOT coalesce((p->>'transfer_only')::boolean,false) THEN
    UPDATE cloud_members SET revoked=true WHERE family_id=s.id AND NOT is_owner;
    UPDATE cloud_invites SET cancelled=true WHERE family_id=s.id AND member_id IS DISTINCT FROM owner_id;
  END IF;
  RETURN CASE WHEN EXISTS(SELECT 1 FROM cloud_devices WHERE member_id=owner_id AND NOT revoked) THEN 'applied' ELSE 'unclaimed' END;
END $$;

REVOKE ALL ON FUNCTION public.cloud_create_challenge(text,text,jsonb,text,text),
  public.cloud_consume_operation(uuid), public.cloud_apply_billing(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.cloud_create_challenge(text,text,jsonb,text,text),
  public.cloud_consume_operation(uuid), public.cloud_apply_billing(jsonb) TO service_role;
COMMIT;
