// SPDX-License-Identifier: MIT
import {
  AbuseGuard,
  ApnsProviderCredentials,
  createRelayWorker,
  EnrollmentToken,
  GatewayDirectory,
  GatewayRelay,
  RelayAccount,
} from "../src";
import { isUuid, parseBearer, type AccountVerifier } from "../src/auth";

export {
  AbuseGuard,
  ApnsProviderCredentials,
  EnrollmentToken,
  GatewayDirectory,
  GatewayRelay,
  RelayAccount,
};

const accounts = new Map([
  ["caller-identity", "11111111-1111-4111-8111-111111111111"],
  ["test-account-a", "11111111-1111-4111-8111-111111111111"],
  ["test-account-b", "22222222-2222-4222-8222-222222222222"],
]);

const testVerifier: AccountVerifier = async (request) => {
  const bearer = parseBearer(request.headers.get("authorization"));
  if (bearer === null) return { ok: false, status: 401, code: "unauthorized" };
  const scoped = /^test-account:([0-9a-f-]{36})$/i.exec(bearer)?.[1];
  const accountId = accounts.get(bearer) ?? (isUuid(scoped) ? scoped : undefined);
  return accountId === undefined
    ? { ok: false, status: 401, code: "unauthorized" }
    : { ok: true, account: { accountId } };
};

export default createRelayWorker(testVerifier, {
  enrollmentFailureAfter: (request) => {
    const value = request.headers.get("x-test-fail-enrollment-after");
    return value === "reserve_account" ||
      value === "issue_token" ||
      value === "begin_activation" ||
      value === "initialize_gateway" ||
      value === "commit_account" ||
      value === "activate_gateway" ||
      value === "register_directory"
      ? value
      : undefined;
  },
  deletionFailureAfter: (request) => {
    const value = request.headers.get("x-test-fail-deletion-after");
    return value === "invalidate_token" ||
      value === "mark_token_terminal" ||
      value === "tombstone_directory" ||
      value === "purge_gateway" ||
      value === "mark_gateway_terminal"
      ? value
      : undefined;
  },
});
