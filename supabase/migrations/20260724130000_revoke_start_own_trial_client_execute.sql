-- SPDX-License-Identifier: MIT
-- Revoke the ability for authenticated clients to self-grant new trials.
--
-- This revocation MUST NOT be deployed before the purchase client has reached
-- full production adoption: an older client would get an error from its Start
-- Free Trial action.
--
--

REVOKE EXECUTE ON FUNCTION public.start_own_trial(text) FROM authenticated;
