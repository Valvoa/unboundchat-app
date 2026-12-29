// SPDX-License-Identifier: MIT
export type RefreshAdmission = {
  admitted: boolean;
  retryAfterSeconds: number;
};

type AdmissionClient = {
  rpc(
    name: string,
    parameters: { p_user_id: string },
  ): PromiseLike<{ data: unknown; error: unknown }>;
};

export function isRefreshAdmission(value: unknown): value is RefreshAdmission {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return false;
  }
  const result = value as Record<string, unknown>;
  return Object.keys(result).length === 2 &&
    typeof result.admitted === "boolean" &&
    typeof result.retryAfterSeconds === "number" &&
    Number.isInteger(result.retryAfterSeconds) &&
    result.retryAfterSeconds >= 0 && result.retryAfterSeconds <= 60 &&
    (result.admitted
      ? result.retryAfterSeconds === 0
      : result.retryAfterSeconds > 0);
}

export function createRefreshAdmission(client: AdmissionClient) {
  return async (userId: string): Promise<RefreshAdmission | null> => {
    try {
      const { data, error } = await client.rpc(
        "admit_sync_subscription_refresh",
        { p_user_id: userId },
      );
      return error == null && isRefreshAdmission(data) ? data : null;
    } catch {
      // Unknown transport outcomes must surface as unavailable at the handler.
      return null;
    }
  };
}
