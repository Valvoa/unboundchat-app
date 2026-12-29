// SPDX-License-Identifier: MIT
// getUser validates the JWT/user, but an unexpired token can outlive logout.
// The caller-scoped RPC checks the live session without exposing auth tables.
export type SessionAuthClient = {
  auth: {
    getUser(): Promise<
      { data: { user: { id: string } | null }; error: unknown }
    >;
  };
  rpc(name: string): PromiseLike<{ data: unknown; error: unknown }>;
};

/** Reporting belongs to the request handler; provider details stay private. */
export class SessionAuthUnavailable extends Error {
  constructor(readonly timedOut: boolean) {
    super("authentication_unavailable");
    this.name = "SessionAuthUnavailable";
  }
}

export function authFailureTimedOut(error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const details = error as {
    name?: unknown;
    status?: unknown;
    originalError?: unknown;
  };
  return details.name === "TimeoutError" || details.name === "AbortError" ||
    details.status === 408 || details.status === 504 ||
    (details.originalError !== undefined && details.originalError !== error &&
      authFailureTimedOut(details.originalError));
}

export function requireAuthAvailable(error: unknown): void {
  if (!error || typeof error !== "object") return;
  const details = error as {
    name?: unknown;
    status?: unknown;
    originalError?: unknown;
  };
  if (authFailureTimedOut(error)) throw new SessionAuthUnavailable(true);
  if (
    details.name === "AuthRetryableFetchError" ||
    details.name === "AuthUnknownError" ||
    details.name === "TypeError" ||
    details.status === 0 || details.status === 429 ||
    (error instanceof Error && details.status === undefined) ||
    (typeof details.status === "number" && details.status >= 500)
  ) throw new SessionAuthUnavailable(false);
}

export async function liveSessionUser(
  client: SessionAuthClient,
): Promise<string | null> {
  const { data, error } = await client.auth.getUser();
  requireAuthAvailable(error);
  if (error || !data.user) return null;
  const probe = await client.rpc("is_own_auth_session_live");
  if (probe.error) throw probe.error;
  return probe.data === true ? data.user.id : null;
}
