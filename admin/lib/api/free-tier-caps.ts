// SPDX-License-Identifier: MIT
import type { FreeTierCaps } from '@/lib/api/admin-data';

// Defaults mirror supabase/functions/free-tier-proxy/index.ts. Set the same
// FREE_TIER_GLOBAL_DAILY_* variables on the admin deployment when the proxy
// uses non-default caps, so the chart reference line matches production.
const DEFAULT_DAILY_COST_USD = 10;
const DEFAULT_DAILY_REQUESTS = 2000;

function positiveEnv(name: string): number | null {
  const raw = process.env[name]?.trim();
  if (!raw) return null;
  const value = Number(raw);
  return Number.isFinite(value) && value > 0 ? value : null;
}

export function freeTierCaps(): FreeTierCaps {
  const cost = positiveEnv('FREE_TIER_GLOBAL_DAILY_COST_USD');
  const requests = positiveEnv('FREE_TIER_GLOBAL_DAILY_REQUESTS');
  return {
    daily_cost_usd: cost ?? DEFAULT_DAILY_COST_USD,
    daily_requests: Math.floor(requests ?? DEFAULT_DAILY_REQUESTS),
    source: cost !== null || requests !== null ? 'environment' : 'default',
  };
}

