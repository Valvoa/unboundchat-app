// SPDX-License-Identifier: MIT
import { requireSupabaseSecretKey } from "../_shared/supabase_secret.ts";
import { createDispatchDatabase } from "./database.ts";
import { createFailureAlertDispatchHandler } from "./handler.ts";

// The platform-injected new secret key (SUPABASE_SECRET_KEYS); a missing or
// malformed key fails closed at startup with a content-free code.
Deno.serve(createFailureAlertDispatchHandler({
  secret: Deno.env.get("FAILURE_ALERT_DISPATCH_SECRET") ?? "",
  database: createDispatchDatabase(
    Deno.env.get("SUPABASE_URL") ?? "",
    requireSupabaseSecretKey(),
  ),
}));
