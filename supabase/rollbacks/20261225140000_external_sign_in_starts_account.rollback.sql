-- SPDX-License-Identifier: MIT
-- Restores the earlier behavior for future sign-ins. Accounts are not changed.
BEGIN;
SET LOCAL lock_timeout = '5s';
DROP TRIGGER start_account_from_external_sign_in ON auth.identities;
DROP TRIGGER require_attached_sign_in ON auth.sessions;
DROP TRIGGER require_attached_sign_in ON auth.flow_state;
DROP TRIGGER note_used_code ON auth.flow_state;
DROP TRIGGER keep_started_account ON auth.users;
DROP FUNCTION private.start_account_from_external_sign_in();
DROP FUNCTION private.require_attached_sign_in();
DROP FUNCTION private.note_used_code();
DROP FUNCTION private.keep_started_account();
DROP TABLE private.account_starts;
COMMIT;
