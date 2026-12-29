-- SPDX-License-Identifier: MIT
-- Restores nothing: read-only catalog probe for migration and rollback verification.
-- never applied automatically; only on the operator's announced rollback
-- Read-only catalog probe: run after gazzo, wipe, or either rollback.
SELECT n.nspname, p.proname, pg_get_function_identity_arguments(p.oid) AS arguments,
       md5(pg_get_functiondef(p.oid)) AS definition_md5,
       p.prosecdef AS security_definer, p.proconfig, p.proacl
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.proname IN
 ('initialize_own_sync_encryption','guard_sync_profile_encryption_identity',
  'wipe_own_sync_data_v2','claim_own_retired_sync_blob_cleanup')
ORDER BY p.proname, arguments;
SELECT signature, to_regprocedure(signature) IS NOT NULL AS function_exists
FROM (VALUES
 ('public.initialize_own_sync_encryption(text,text,text,text,bigint)'),
 ('public.guard_sync_profile_encryption_identity()'),
 ('public.wipe_own_sync_data_v2(bigint,text)'),
 ('public.claim_own_retired_sync_blob_cleanup(bigint,text,text[])')) AS f(signature);
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS arguments,
       CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS grantee,
       a.privilege_type, a.is_grantable
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
WHERE n.nspname='public' AND p.proname IN
 ('initialize_own_sync_encryption','guard_sync_profile_encryption_identity',
  'wipe_own_sync_data_v2','claim_own_retired_sync_blob_cleanup')
ORDER BY p.proname, arguments, grantee;
