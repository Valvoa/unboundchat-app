-- SPDX-License-Identifier: MIT
-- Encrypted SSH target and grant authority. Plaintext target addresses,
-- credentials, fingerprints, and conversation identifiers never reach SQL.
-- A client must read the latest revision before every SSH action.
BEGIN;

CREATE TABLE IF NOT EXISTS public.user_ssh_authority (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  reset_generation BIGINT NOT NULL CHECK (reset_generation >= 0),
  revision BIGINT NOT NULL DEFAULT 1 CHECK (revision >= 1),
  ciphertext TEXT NOT NULL,
  nonce TEXT NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.user_ssh_authority ENABLE ROW LEVEL SECURITY;

CREATE POLICY "ssh authority owner read" ON public.user_ssh_authority
  FOR SELECT TO authenticated USING (auth.uid() = user_id);
CREATE POLICY "ssh authority owner insert" ON public.user_ssh_authority
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);
CREATE POLICY "ssh authority owner update" ON public.user_ssh_authority
  FOR UPDATE TO authenticated USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- Even a buggy client cannot lower a revision or silently replace one at the
-- same revision. A reset may change the generation only with a new revision.
CREATE OR REPLACE FUNCTION public.ssh_authority_revision_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NEW.revision <> OLD.revision + 1 OR
     NEW.reset_generation < OLD.reset_generation THEN
    RAISE EXCEPTION 'SSH authority revision conflict' USING ERRCODE = '23514';
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER ssh_authority_revision_guard
  BEFORE UPDATE ON public.user_ssh_authority
  FOR EACH ROW EXECUTE FUNCTION public.ssh_authority_revision_guard();

COMMIT;
