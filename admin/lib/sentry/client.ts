// SPDX-License-Identifier: MIT
const SENTRY_BASE = 'https://sentry.io/api/0';

export class SentryNotConfiguredError extends Error {
  constructor() {
    super('Sentry is not configured');
    this.name = 'SentryNotConfiguredError';
  }
}

interface SentryConfig {
  token: string;
  org: string;
  project: string;
}

function sentryConfig(): SentryConfig {
  const token = process.env.SENTRY_AUTH_TOKEN?.trim();
  const org = process.env.SENTRY_ORG?.trim();
  const project = process.env.SENTRY_PROJECT?.trim();
  if (!token || !org || !project) throw new SentryNotConfiguredError();
  return { token, org, project };
}

interface SentryResponse {
  body: unknown;
  hits: number | null;
}

async function sentryFetch(
  path: (config: SentryConfig) => string,
  params: Record<string, string>
): Promise<SentryResponse> {
  const config = sentryConfig();
  const url = new URL(`${SENTRY_BASE}${path(config)}`);
  Object.entries(params).forEach(([k, v]) => url.searchParams.set(k, v));

  const res = await fetch(url.toString(), {
    headers: { Authorization: `Bearer ${config.token}` },
    cache: 'no-store',
  });

  if (!res.ok) {
    throw new Error(`Sentry API error: ${res.status}`);
  }

  const hitsHeader = res.headers.get('x-hits');
  const hits = hitsHeader !== null && /^\d+$/.test(hitsHeader) ? Number(hitsHeader) : null;
  return { body: await res.json(), hits };
}

// The first `limit` issues matching `query`, plus Sentry's total match count
// (X-Hits) so the console can say when the list is capped.
export async function getSentryIssues(query = 'is:unresolved', limit = 25) {
  return sentryFetch(
    ({ org, project }) => `/projects/${org}/${project}/issues/`,
    { query, limit: String(limit), statsPeriod: '14d' }
  );
}

export async function getSentryStats(
  stat: 'received' | 'rejected' | 'blacklisted',
  resolution: string,
  sinceUnixSeconds: number
) {
  return sentryFetch(
    ({ org, project }) => `/projects/${org}/${project}/stats/`,
    { stat, resolution, since: String(sinceUnixSeconds) }
  );
}
