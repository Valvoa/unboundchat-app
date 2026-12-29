// SPDX-License-Identifier: MIT
import { revenueCatWebhookHandler } from "./runtime.ts";

Deno.serve(revenueCatWebhookHandler);
