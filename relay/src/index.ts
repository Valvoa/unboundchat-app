// SPDX-License-Identifier: MIT
import { autoEnabled } from "./mailbox/add-auto-wire";
import { addCodeEnabled, addCodeObjectName } from "./mailbox/add-code";
import { deliverFailureAlerts } from "./failure-alerts";
import { admitGuestBoot, guestAdmissionMode } from "./mailbox/guest-admission";
import { MailboxError, boundedBody, decode } from "./mailbox/wire";
import { handleConversationAppRoute, parseConversationQuery } from "./conversation-app-routes";
import { requestRelayGrant } from "./grants/relay-grant";
import { cloudErrorStatuses, cloudLog, cloudPlanEnforcement } from "./grants/cloud-plan";
import { conversationErrorStatuses, isV3Contract } from "./conversation-protocol";
import { fallbackProxyPreAuthLimit } from "./fallback-proxy";
import {
  isDrillSubjectAccount,
  OperationUnavailableError,
  operationDeploymentMode,
} from "./operation-control";
import { previewKeys, parsePreviewCredential, verifyPreviewIngress, invalidPreviewCredentialReason, type PreviewReason } from "./preview-credential";
import { isAnswerPromptAction, isStopRunAction } from "./prompt-protocol";
import {
  type AccountVerifier,
  isUuid,
  parseBearer,
  verifyAccountRequest,
} from "./auth";
import {
  selectAbuseBucketKeys,
  deriveAbuseBucketNames,
  abuseBucketSelectionIsCurrent,
  type AbuseRouteFamily,
  constantTimeSecretEqual,
  verifySelectedEnrollmentTokenEnvelope,
  deriveAssignedGatewayId,
  signInternalProof,
  signRichInternalProof,
} from "./crypto";
import type { EnrollmentFailureStep } from "./enrollment-token";
import {
  ENROLLMENT_TTL_SECONDS,
  GATEWAY_AUTH_RATE_LIMIT,
  GATEWAY_AUTH_RATE_WINDOW_MS,
  MAX_ENROLLMENT_BODY_BYTES,
  MAX_JSON_BODY_BYTES,
  PRE_AUTH_RATE_LIMIT,
  PRE_AUTH_RATE_WINDOW_MS,
  INTERNAL_PROOF_TTL_SECONDS,
  OPERATOR_READ_RATE_LIMIT,
  OPERATOR_READ_RATE_WINDOW_MS,
  OPERATOR_RETIRE_RATE_LIMIT,
  OPERATOR_RETIRE_RATE_WINDOW_MS,
  SERVICE_DELETE_FAILURE_RATE_LIMIT,
  SERVICE_DELETE_FAILURE_RATE_WINDOW_MS,
} from "./limits";
import {
  isGatewayId,
  parseGatewayToken,
  selectedNewHermesConnectionDescriptorProfile,
} from "./protocol";
import {
  isSendTextAction,
  isSendReplyAction,
  isSendMediaAction,
  offersFixedBaseV2,
  parseCapabilityAcceptance,
  parseAppProtocolVersion,
  parseMaximumProtocolVersion,
  protocolDescriptorForHermesProfile,
  type AppProtocolCapability,
} from "./app-protocol";
import {
  requestedOptionalCapabilities,
  validateCapabilityRevision,
  validateOptionalCapabilities,
} from "./app-capability-profile";
import type { GatewayAccess, GatewayStatus } from "./types";
import type {
  ActivationFence,
  OrdinaryGatewayRevokeResult,
  OrdinaryMediaVerdict,
} from "./relay-account";
import {
  TERMINAL_CHILD_RPC_BUDGET_MS,
  type TerminalDirectoryProof,
  type TerminalGatewayProof,
  type TerminalMediaExpectation,
  type TerminalPurgeStatus,
} from "./terminal-account-purge";
import type { MediaDispositionInput } from "./gateway-relay";
import {
  mediaStatusHttp,
  mediaEnvironmentAvailable,
  parseAppMediaHeaders,
} from "./private-media";

// Optional runtime-injected preview credential ring. Its absence preserves the
// existing disabled preview contract; generated Wrangler types own bindings.
declare global { interface Env { RELAY_PREVIEW_KEYS?: string; } }

export { AbuseGuard } from "./abuse-guard";
export { EnrollmentToken } from "./enrollment-token";
export { GatewayDirectory } from "./gateway-directory";
export { ApnsProviderCredentials } from "./apns-provider-credentials";
export { GatewayRelay } from "./gateway-relay";
export { RelayAccount } from "./relay-account";
export type * from "./terminal-account-purge";
export { buildWakePayload } from "./push";
export type {
  PushDeliveryResult,
  PushRetryFloor,
  PushRetryScope,
} from "./push";
export { FcmClient } from "./fcm";
export type { FcmSendResult, FcmWakeSender } from "./fcm";
export type * from "./types";

type DeletionFailureStep =
  | "invalidate_token"
  | "mark_token_terminal"
  | "tombstone_directory"
  | "purge_gateway"
  | "mark_gateway_terminal"
  // Proof-carrying single-gateway revoke. Appended, never reordered: the five
  // ordinary steps above are named by existing tests.
  | "gateway_terminal_proof"
  | "directory_terminal_proof"
  | "record_gateway_proof"
  | "revoke_invalidate_token";

export interface RelayWorkerTestHooks {
  enrollmentFailureAfter?: (request: Request) => EnrollmentFailureStep | undefined;
  deletionFailureAfter?: (request: Request) => DeletionFailureStep | undefined;
}

type JsonReadResult =
  | { ok: true; value: Record<string, unknown> }
  | { ok: false; status: 400 | 413 | 415; code: string };

type BodyReadResult =
  | { ok: true; bytes: Uint8Array }
  | { ok: false; status: 400 | 413; code: string };

export function createRelayWorker(
  verifier: AccountVerifier = verifyAccountRequest,
  testHooks: RelayWorkerTestHooks = {},
): { fetch(request: Request, env: Env): Promise<Response>; scheduled(controller: ScheduledController, env: Env, ctx: ExecutionContext): void } {
  return {
    scheduled(_controller, env, ctx) {
      ctx.waitUntil(deliverFailureAlerts(env));
    },
    async fetch(request, env): Promise<Response> {
      cloudPlanEnforcement(env);
      guestAdmissionMode(env);
      try {
        const url = new URL(request.url);
        if (url.pathname.startsWith("/__stock/")) return notFound();
        if (url.pathname.startsWith("/e2e/v7/add-auto/")) {
          const noStore = { "cache-control": "no-store" };
          const fail = (error: string, status = 400) => {
            console.log(JSON.stringify({ code: "add_auto.negotiate.blocked", side: "relay", mode: autoEnabled(env) ? "bearer_v1" : "disabled", errorType: "MailboxError", errorCode: error }));
            return Response.json({ error }, { status, headers: noStore });
          };
          const path = url.pathname.slice("/e2e/v7/add-auto/".length);
          const bound = ["status", "evidence"].includes(path);
          if (!["availability", "fetch", "ticket", "ticket/wait", "ticket/terminal", "ticket/read", "status", "evidence"].includes(path)) {
            return await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS) ?? fail("not_found", 404);
          }
          if (!autoEnabled(env) && ["availability", "fetch"].includes(path)) return fail("not_found", 404);
          if (url.protocol !== "https:" || (bound ? ([...url.searchParams.keys()].join(",") !== "binding" || url.searchParams.getAll("binding").length !== 1) : url.search !== "")) return fail("invalid_shape");
          const get = ["availability", "ticket/read"].includes(path);
          if (request.method !== (get ? "GET" : "POST") || get && request.body !== null) return fail("invalid_shape");
          if (operationDeploymentMode(env) !== "serving") return fail("temporarily_unavailable", 503);
          if (path === "availability") return Response.json({ enabled: true }, { headers: noStore });
          const guarded = await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS);
          if (guarded !== null) return guarded;
          if (bound) {
            const binding = url.searchParams.get("binding"); if (!binding || !isGatewayId(binding)) return fail("invalid_shape");
            return await env.GATEWAY_RELAY.getByName(binding).fetch(request);
          }
          if (path === "ticket/read") return await env.GATEWAY_RELAY.getByName(addCodeObjectName(url.origin)).fetch(request);
          let account: string | undefined;
          if (path === "fetch" && request.headers.has("authorization")) {
            const auth = await verifier(request, env); if (!auth.ok) return fail("unauthenticated", 401); account = auth.account.accountId;
          }
          return await env.GATEWAY_RELAY.getByName(addCodeObjectName(url.origin)).addAutoPublic(request, account);
        }
        if (url.pathname.startsWith("/e2e/v6/add-code/")) {
          if (!["availability", "fetch", "ticket", "status", "terminal"].some(name => url.pathname === `/e2e/v6/add-code/${name}`)) {
            return await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS) ?? notFound();
          }
          console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: addCodeEnabled(env) }));
          if (!addCodeEnabled(env)) {
            const recovery = ["status", "terminal", "ticket"].some(name => url.pathname === `/e2e/v6/add-code/${name}`);
            if (!recovery) return notFound();
            if (request.method === "POST") {
              try { decode(await boundedBody(request.clone(), url.pathname.endsWith("/ticket") ? 10240 : 2048)); }
              catch (error) { console.log(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "MailboxError", errorCode: "not_found" })); return notFound(); }
            } else return notFound();
          }
          const availability = url.pathname === "/e2e/v6/add-code/availability";
          if (availability && request.method !== "GET") return notFound();
          const bindingRead = ["/e2e/v6/add-code/status", "/e2e/v6/add-code/terminal"].includes(url.pathname);
          if (operationDeploymentMode(env) !== "serving") {
            console.log(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "DeploymentMode", errorCode: "temporarily_unavailable" }));
            return unavailable();
          }
          // Static discovery must leave the fetch/ticket pre-auth budget intact.
          if (availability) return json({ enabled: true });
          // Ingress IP budget also covers malformed/oversized bodies and route misses.
          const guarded = await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS);
          if (guarded !== null) {
            console.log(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "AbuseGuard", errorCode: guarded.status === 429 ? "quota_exceeded" : "temporarily_unavailable" }));
            return guarded;
          }
          if (bindingRead) {
            const binding = url.searchParams.get("binding");
            if (binding === null || !isGatewayId(binding)) {
              console.log(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "MailboxError", errorCode: "invalid_shape" }));
              return jsonError("invalid_shape", 400);
            }
            return await env.GATEWAY_RELAY.getByName(binding).fetch(request);
          }
          let account: string | undefined;
          if (request.headers.has("authorization")) {
            const auth = await verifier(request, env);
            if (!auth.ok) {
              console.log(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "AccountAuth", errorCode: auth.code }));
              return jsonError(auth.code, auth.status);
            }
            account = auth.account.accountId;
          }
          return await env.GATEWAY_RELAY.getByName(addCodeObjectName(url.origin)).addCodePublic(request, account);
        }
        const witnessRoute = /^\/e2e\/v1\/witness\/(gw-[A-Za-z0-9_-]{1,80})$/.exec(url.pathname);
        if (witnessRoute) {
          if (operationDeploymentMode(env) !== "serving") return unavailable();
          const guarded = await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS);
          if (guarded !== null) return guarded;
          return await env.GATEWAY_RELAY.getByName(witnessRoute[1]!).fetch(request);
        }
        const mailboxUrl = /^\/e2e\/v1(?:\/blobs\/(gw-[A-Za-z0-9_-]{1,80})\/[0-9a-f]{32}\/(?:0|[1-9][0-9]{0,3}))?$/.exec(url.pathname);
        if (mailboxUrl) {
          if (operationDeploymentMode(env) !== "serving") return unavailable();
          const guarded = await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS);
          if (guarded !== null) return guarded;
          const binding = mailboxUrl[1] ?? url.searchParams.get("binding");
          if (binding === null || !isGatewayId(binding)) return jsonError("invalid_shape", 400);
          if (url.pathname === "/e2e/v1" && request.headers.has("x-unbound-boot-proof") && !request.headers.has("authorization") && !request.headers.has("x-unbound-service-grant")) {
            try {
              const admission = await admitGuestBoot(request, binding, env);
              return await env.GATEWAY_RELAY.getByName(binding).fetchGuestBoot(request, admission);
            } catch (error) {
              if (error instanceof MailboxError) return jsonError(error.code, error.status);
              throw error;
            }
          }
          return await env.GATEWAY_RELAY.getByName(binding).fetch(request);
        }
        const previewMatch = /^\/v1\/relay\/gateways\/([^/]+)\/devices\/([^/]+)\/(preview-credential|notification-preview)$/.exec(url.pathname);
        const operationMode = operationDeploymentMode(env);
        if (operationMode === "quarantine" ||
            (operationMode === "paused" && !isOperationCleanupRequest(request, url))) {
          return previewMatch === null ? unavailable() : previewRefusal("operation_unavailable", unavailable(), previewMatch[3] === "preview-credential");
        }
        if (previewMatch !== null) {
          try {
            return await handlePreviewRoute(request, env, verifier, previewMatch);
          } catch (error) {
            void error;
            return previewRefusal("internal_error", unavailable(), previewMatch[3] === "preview-credential");
          }
        }
        if (url.pathname === "/relay/idp") {
          if (request.method !== "GET") return methodNotAllowed(["GET"]);
          const guarded = await consumeAbuse(
            request, env, "enroll", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS,
          );
          if (guarded !== null) return guarded;
          // Stock Hermes requires an ambient identity token before enrollment.
          // This public placeholder is not a credential; the one-use enrollment
          // token authorizes pairing. No Nous identity or account is needed.
          return new Response("unboundchat_relay_enrollment_needs_no_identity", {
            headers: {
              "content-type": "text/plain; charset=utf-8",
              "cache-control": "no-store",
            },
          });
        }
        if (url.pathname === "/relay/enroll" && request.method === "POST") {
          return await enroll(
            request,
            env,
            testHooks.enrollmentFailureAfter?.(request),
          );
        }
        if (url.pathname === "/relay/media" ||
            url.pathname.startsWith("/relay/media/")) {
          return await connectHermes(request, env);
        }
        if (
          url.pathname === "/relay" &&
          request.headers.get("upgrade")?.toLowerCase() === "websocket"
        ) {
          return await connectHermes(request, env);
        }
        if (url.pathname === "/internal/v1/operations") {
          if (request.method !== "POST") return methodNotAllowed(["POST"]);
          // Reuse the existing operator token, constant-time authentication and
          // mutation rate limit. Account/session credentials grant no access.
          const denied = await authorizeOperatorRetire(request, env);
          if (denied !== null) {
            cloudLog("ops_alert_test", "blocked", { errorType: denied.status === 429 ? "RateLimitError" : "AuthorizationError", errorCode: denied.status === 429 ? "ops_alert_test_rate_limited" : "ops_alert_test_unauthorized" });
            return denied;
          }
          const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
          if (!body.ok) {
            cloudLog("ops_alert_test", "failed", { errorType: "ValidationError", errorCode: "ops_alert_test_invalid_request" });
            return jsonError(body.code, body.status);
          }
          if (url.search !== "" || !hasExactKeys(body.value, ["operation"]) || body.value.operation !== "ops_alert_test") {
            cloudLog("ops_alert_test", "failed", { errorType: "ValidationError", errorCode: "ops_alert_test_invalid_request" });
            return jsonError("invalid_request", 400);
          }
          cloudLog("ops_alert_test", "started", { errorType: "none" });
          try {
            await env.ABUSE_GUARD.getByName("guest-global:v1").opsAlertTest();
            cloudLog("ops_alert_test", "ok", { errorType: "none" });
            return json({ operation: "ops_alert_test", status: "queued" }, 202);
          } catch (error) {
            void error;
            cloudLog("ops_alert_test", "failed", { errorType: "Error", errorCode: "ops_alert_test_dispatch_failed" });
            return unavailable();
          }
        }
        const purgeMatch = /^\/internal\/v1\/accounts\/([^/]+)\/purge$/.exec(
          url.pathname,
        );
        const terminalPurgeMatch =
          /^\/internal\/v1\/accounts\/([^/]+)\/terminal-purge$/.exec(
            url.pathname,
          );
        if (terminalPurgeMatch !== null) {
          if (request.method !== "POST") return methodNotAllowed(["POST"]);
          return await beginTerminalPurgeService(
            request,
            env,
            terminalPurgeMatch[1] ?? "",
          );
        }
        const terminalPurgeReadMatch =
          /^\/internal\/v1\/accounts\/([^/]+)\/terminal-purge\/([^/]+)$/.exec(
            url.pathname,
          );
        if (terminalPurgeReadMatch !== null) {
          if (request.method !== "GET") return methodNotAllowed(["GET"]);
          return await readTerminalPurgeService(
            request,
            env,
            terminalPurgeReadMatch[1] ?? "",
            terminalPurgeReadMatch[2] ?? "",
          );
        }
        const accountInspectMatch =
          /^\/internal\/v1\/accounts\/([^/]+)\/inspect$/.exec(url.pathname);
        if (accountInspectMatch !== null) {
          if (request.method !== "GET") return methodNotAllowed(["GET"]);
          return await inspectAccountService(
            request,
            env,
            accountInspectMatch[1] ?? "",
          );
        }
        const gatewayOperatorMatch =
          /^\/internal\/v1\/accounts\/([^/]+)\/gateways\/([^/]+)\/(expire-now|retire-legacy-keys|status|inspect)$/
            .exec(url.pathname);
        if (gatewayOperatorMatch !== null) {
          const accountId = gatewayOperatorMatch[1] ?? "";
          const gatewayId = gatewayOperatorMatch[2] ?? "";
          if (gatewayOperatorMatch[3] === "expire-now") {
            if (request.method !== "POST") return methodNotAllowed(["POST"]);
            return await expireNowService(request, env, accountId, gatewayId);
          }
          if (gatewayOperatorMatch[3] === "retire-legacy-keys") {
            if (request.method !== "POST") return methodNotAllowed(["POST"]);
            return await retireLegacyKeysService(
              request,
              env,
              accountId,
              gatewayId,
            );
          }
          if (request.method !== "GET") return methodNotAllowed(["GET"]);
          return gatewayOperatorMatch[3] === "status"
            ? await operatorStatusService(request, env, accountId, gatewayId)
            : await inspectGatewayService(request, env, accountId, gatewayId);
        }
        if (purgeMatch !== null) {
          if (request.method !== "POST") return methodNotAllowed(["POST"]);
          return await purgeAccountService(
            request,
            env,
            purgeMatch[1] ?? "",
            testHooks.deletionFailureAfter?.(request),
          );
        }
        if (
          url.pathname === "/v1/relay" ||
          url.pathname.startsWith("/v1/relay/")
        ) {
          return await handleAppRoute(request, env, verifier, testHooks);
        }
        return notFound();
      } catch (error) {
        const reason = error instanceof OperationUnavailableError
          ? "operation_unavailable"
          : error instanceof TypeError ? "type_error"
          : error instanceof Error ? "unexpected_error" : "non_error";
        try { console.log(JSON.stringify({ kind: "worker_failure", reason })); }
        catch (logError) { void logError; /* Logging cannot change the response. */ }
        return unavailable();
      }
    },
  };
}

/** Ingress pause admits only existing authenticated revocation/deletion routes.
 * It is not evidence that already-admitted DO work has drained.
 */
function isOperationCleanupRequest(request: Request, url: URL): boolean {
  const path = url.pathname;
  if (request.method === "POST" && /^\/internal\/v1\/accounts\/[^/]+\/(purge|terminal-purge)$/.test(path)) return true;
  if (request.method === "GET" && /^\/internal\/v1\/accounts\/[^/]+\/terminal-purge\/[^/]+$/.test(path)) return true;
  // Operator inspection is read-only and answers from bounded identity reads,
  // so a paused deployment can still be looked at. The expire-now drill and the
  // status readback mutate or admit and are deliberately absent from this list.
  if (request.method === "GET" &&
      (/^\/internal\/v1\/accounts\/[^/]+\/inspect$/.test(path) ||
        /^\/internal\/v1\/accounts\/[^/]+\/gateways\/[^/]+\/inspect$/.test(path))) {
    return true;
  }
  return request.method === "DELETE" && (path === "/v1/relay/account" ||
    /^\/v1\/relay\/gateways\/[^/]+$/.test(path) ||
    /^\/v1\/relay\/gateways\/[^/]+\/devices\/[^/]+(?:\/push-token)?$/.test(path));
}

export default createRelayWorker();

async function enroll(
  request: Request,
  env: Env,
  testFailureAfter?: EnrollmentFailureStep,
): Promise<Response> {
  const guarded = await consumeAbuse(
    request,
    env,
    "enroll",
    PRE_AUTH_RATE_LIMIT,
    PRE_AUTH_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  // Presence only for stock Hermes compatibility. Never retain, log, verify or
  // forward this bearer: the enrollment token is the sole pairing credential.
  if (parseBearer(request.headers.get("authorization")) === null) {
    return unauthorized();
  }
  const body = await readJsonObject(request, MAX_ENROLLMENT_BODY_BYTES);
  if (!body.ok) return jsonError(body.code, body.status);
  if (!hasExactKeys(body.value, ["enrollmentToken", "gatewayId"])) {
    return jsonError("invalid_request", 400);
  }
  const enrollmentToken = body.value.enrollmentToken;
  const gatewayId = body.value.gatewayId;
  if (typeof enrollmentToken !== "string" || typeof gatewayId !== "string") {
    return jsonError("invalid_request", 400);
  }
  if (!isGatewayId(gatewayId)) return forbidden();
  const envelope = await verifySelectedEnrollmentTokenEnvelope(
    enrollmentToken,
    env,
  );
  if (envelope === null) return forbidden();
  const assignedGatewayId = await deriveAssignedGatewayId(envelope.tokenDoId, envelope, env);
  let id: DurableObjectId;
  try {
    id = env.ENROLLMENT_TOKEN.idFromString(envelope.tokenDoId);
  } catch (error) {
    void error;
    return forbidden();
  }
  try {
    const result = await env.ENROLLMENT_TOKEN.get(id).redeem({
      secret: envelope.secret,
      gatewayId: assignedGatewayId,
      envelope: { formatVersion: envelope.formatVersion, signingKeyVersion: envelope.signingKeyVersion, routingKeyVersion: envelope.routingKeyVersion },
      testFailureAfter,
    });
    return result === null ? forbidden() : json(result);
  } catch (error) {
    const code = error instanceof Error ? error.message : "";
    if (code === "enrollment_code_used") return jsonError(code, 409);
    if (Object.hasOwn(cloudErrorStatuses, code)) return mapError(error);
    return unavailable();
  }
}

async function connectHermes(request: Request, env: Env): Promise<Response> {
  const guarded = await consumeAbuse(
    request,
    env,
    "gateway_auth",
    GATEWAY_AUTH_RATE_LIMIT,
    GATEWAY_AUTH_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  const token = parseBearer(request.headers.get("authorization"));
  const parsed = token === null ? null : parseGatewayToken(token);
  if (parsed === null) return unauthorized();
  const directory = await env.GATEWAY_DIRECTORY.getByName(
    parsed.gatewayId,
  ).lookup(parsed.gatewayId);
  if (directory === null) return unauthorized();
  const gateway = env.GATEWAY_RELAY.getByName(parsed.gatewayId);
  const headers = new Headers(request.headers);
  headers.set("x-unbound-account-generation", directory.accountGeneration);
  headers.set("x-unbound-gateway-generation", directory.gatewayGeneration);
  return gateway.fetch(
    new Request(request, { headers }),
  );
}

function previewRefusal(reason: PreviewReason, response: Response, mint: boolean): Response {
  response.headers.set("x-hermes-preview-reason", reason);
  try { console.log(JSON.stringify({ kind: "hermes_preview_refusal", route: mint ? "credential" : "notification", reason, status: response.status })); }
  catch (logError) { void logError; /* Logging cannot change the response. */ }
  return response;
}

async function handlePreviewRoute(
  request: Request, env: Env, verifier: AccountVerifier, match: RegExpExecArray,
): Promise<Response> {
  const guarded = await consumeAbuse(request, env, "app_auth", PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS);
  if (guarded !== null) return previewRefusal(guarded.status === 429 ? "rate_limited" : "internal_error", guarded, match[3] === "preview-credential");
  const routeGateway = match[1]!;
  if (isGatewayId(routeGateway) && await env.GATEWAY_DIRECTORY.getByName(routeGateway).getBindingMode(routeGateway) === "e2e_v1") return jsonError("downgrade_refused", 409);
  if (previewKeys(env.RELAY_PREVIEW_KEYS) === null) return previewRefusal("keys_unavailable", request.method === "HEAD" ? empty(503) : jsonError("preview_unavailable", 503), match[3] === "preview-credential");
  const mint = match[3] === "preview-credential";
  const refuse = (reason: PreviewReason, response: Response) => previewRefusal(reason, response, mint);
  if (request.method === "HEAD") return refuse("method_not_allowed", empty(405, { allow: mint ? "POST" : "GET" }));
  if (request.method !== (mint ? "POST" : "GET")) return refuse("method_not_allowed", methodNotAllowed([mint ? "POST" : "GET"]));
  const gatewayId = match[1]!;
  const deviceId = match[2]!;
  if (!isGatewayId(gatewayId) || !isUuid(deviceId)) return refuse("invalid_request", unauthorized());
  const header = request.headers.get("authorization") ?? "";
  const credential = header.startsWith("HermesPreview ") ? header.slice(14) : "";
  const envelope = mint ? null : parsePreviewCredential(credential);
  let accountId: string;
  if (mint) {
    const verified = await verifier(request, env);
    if (!verified.ok) return refuse(verified.status === 503 ? "operation_unavailable" : "account_inactive", verificationResponse(verified));
    accountId = verified.account.accountId;
  } else {
    if (envelope === null) return refuse(invalidPreviewCredentialReason(credential), unauthorized());
    if (!await verifyPreviewIngress(envelope, gatewayId, deviceId, previewKeys(env.RELAY_PREVIEW_KEYS)!)) return refuse("signature_invalid", unauthorized());
    accountId = envelope.accountId;
  }
  try {
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const access = await account.getActiveGateway(accountId, gatewayId);
    if (access === null) return refuse("account_inactive", unauthorized());
    const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
    if (mint) return json(await gateway.issuePreviewCredential({ ...access, deviceId }));
    const url = new URL(request.url);
    if (url.searchParams.get("protocolVersion") === "3") {
      const parsed = parseConversationQuery(url);
      if (parsed === null || !isV3Contract("PreviewReadQuery",parsed) || parsed.deviceId !== deviceId) return refuse("invalid_request",jsonError("invalid_request",400));
      const acceptance=parseCapabilityAcceptance(url.searchParams.getAll("accept"))!;
      const result = await gateway.readConversationPreview({...access,deviceId,credential,
        channelId:parsed.channelId as string,conversationId:parsed.conversationId as string,
        deviceGeneration:parsed.deviceGeneration as string,capabilityRevision:parsed.capabilityRevision as number,
        acceptedCapabilities:[...acceptance.accepted],eventId:parsed.eventId as string,cursor:parsed.cursor as number});
      return typeof result === "string" ? refuse(result,empty(204)) : json(result);
    }
    const channelId = url.searchParams.get("channel_id") ?? "";
    const eventId = url.searchParams.get("event_id") ?? "";
    const rawCursor = url.searchParams.get("cursor") ?? "";
    const invalidQuery = ["channel_id", "event_id", "cursor"].some((key) => url.searchParams.getAll(key).length !== 1) ||
        Array.from(url.searchParams.keys()).some((key) => !["channel_id", "event_id", "cursor"].includes(key)) ||
        channelId.length < 1 || channelId.length > 200 || eventId.length < 1 || eventId.length > 200 ||
        !/^[1-9][0-9]*$/.test(rawCursor) || !Number.isSafeInteger(Number(rawCursor));
    const result = await gateway.readNotificationPreview({ ...access, deviceId, credential,
      channelId, eventId, cursor: Number(rawCursor), invalidQuery });
    return typeof result === "string" ? refuse(result, empty(204)) : json(result);
  } catch (error) {
    const code = error instanceof Error ? error.message : "";
    if (Object.hasOwn(conversationErrorStatuses,code)) return jsonError(code,conversationErrorStatuses[code as keyof typeof conversationErrorStatuses]);
    if (code === "stale_capability_profile" || code === "device_generation_mismatch") return refuse("generation_changed",jsonError(code,403));
    if (code === "unsupported_capabilities") return refuse("invalid_request",jsonError(code,406));
    if (code === "preview_invalid_request") return refuse("invalid_request", jsonError("invalid_request", 400));
    if (code === "preview_unavailable") return refuse("keys_unavailable", jsonError(code, 503));
    if (code === "preview_rate_limited") return refuse("rate_limited", rateLimited(60));
    if (code === "preview_signature_invalid") return refuse("signature_invalid", unauthorized());
    if (code === "preview_credential_expired") return refuse("credential_expired", unauthorized());
    if (code === "preview_push_revision_changed") return refuse("push_revision_changed", unauthorized());
    if (code === "preview_generation_changed") return refuse("generation_changed", unauthorized());
    if (code === "preview_account_inactive") return refuse("account_inactive", unauthorized());
    if (code === "account_access_denied") return refuse("account_inactive", unauthorized());
    if (code === "preview_unauthorized" || code === "device_not_found" || code === "device_revoked" || code === "device_expired")
      return refuse("device_inactive", unauthorized());
    if (code === "operation_paused" || error instanceof OperationUnavailableError) return refuse("operation_unavailable", unavailable());
    // A storage or crypto fault does not prove the credential is stale.
    return refuse("internal_error", unavailable());
  }
}

async function handleAppRoute(
  request: Request,
  env: Env,
  verifier: AccountVerifier,
  testHooks: RelayWorkerTestHooks,
): Promise<Response> {
  const guarded = await consumeAbuse(
    request,
    env,
    "app_auth",
    PRE_AUTH_RATE_LIMIT,
    PRE_AUTH_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  const routeGateway = /^\/v1\/relay\/gateways\/(gw-[A-Za-z0-9_-]{1,80})(?:\/|$)/.exec(new URL(request.url).pathname)?.[1];
  if (routeGateway && await env.GATEWAY_DIRECTORY.getByName(routeGateway).getBindingMode(routeGateway) === "e2e_v1") return jsonError("downgrade_refused", 409);
  const verification = await verifier(request, env);
  if (!verification.ok) return verificationResponse(verification);
  const accountId = verification.account.accountId;
  const url = new URL(request.url);
  const protocolValues = url.searchParams.getAll("protocolVersion");
  if (request.method === "POST" && /^\/v1\/relay\/gateways\/[^/]+\/actions$/.test(url.pathname) && protocolValues.length > 1) {
    return jsonError("invalid_request", 422);
  }
  const protocolVersion = parseAppProtocolVersion(
    protocolValues.length <= 1 ? protocolValues[0] ?? null : "",
  );
  if (protocolVersion === null) return unsupportedProtocolVersion();
  const account = env.RELAY_ACCOUNT.getByName(accountId);

  if (url.pathname === "/v1/relay/enrollment-tokens") {
    if (request.method !== "POST") return methodNotAllowed(["POST"]);
    return issueEnrollmentToken(
      request,
      env,
      accountId,
      testHooks.enrollmentFailureAfter?.(request),
    );
  }

  if (url.pathname === "/v1/relay/account") {
    if (request.method !== "DELETE") return methodNotAllowed(["DELETE"]);
    const expectedGeneration = parseIfMatch(request.headers.get("if-match"));
    if (expectedGeneration === null) return preconditionRequired();
    const rate = await account.consumeAppRate({ accountId, kind: "write" });
    // Deletion itself must remain possible when ordinary writes used the window.
    // Once deletion began, allow bounded recovery attempts without replaying
    // the whole purge for every duplicate request.
    if (rate.deleting) {
      const recovery = await consumeAbuse(request, env, "account_delete_recovery", 1,
        60_000, accountId);
      if (recovery !== null) return recovery;
    }
    return purgeAccount(
      env,
      accountId,
      expectedGeneration,
      testHooks.deletionFailureAfter?.(request),
    );
  }

  const rateKind = request.method === "GET" ? "read" : "write";
  const rate = await account.consumeAppRate({ accountId, kind: rateKind });
  if (!rate.allowed) {
    if (rate.terminal) return jsonError("account_deleted", 409);
    if (rate.deleting) return jsonError("account_deleting", 409);
    return rateLimited(rate.retryAfter);
  }

  if (url.pathname === "/v1/relay/protocol") {
    if (request.method !== "GET") return methodNotAllowed(["GET"]);
    if (
      url.searchParams.getAll("maxVersion").length !== 1 ||
      Array.from(url.searchParams.keys()).some((key) =>
        key !== "maxVersion" && key !== "accept"
      )
    ) {
      return jsonError("invalid_request", 422);
    }
    const maximumVersion = parseMaximumProtocolVersion(
      url.searchParams.get("maxVersion"),
    );
    if (maximumVersion === null) return jsonError("invalid_request", 422);
    const acceptance = parseCapabilityAcceptance(
      url.searchParams.getAll("accept"),
    );
    if (acceptance === null) return jsonError("invalid_request", 422);
    if (maximumVersion >= 2 && !offersFixedBaseV2(acceptance)) {
      return unsupportedCapabilities();
    }
    return json(protocolDescriptorForHermesProfile(
      maximumVersion,
      acceptance.accepted.filter((name) =>
        name !== "private_media" || mediaEnvironmentAvailable(env)
      ),
      selectedNewHermesConnectionDescriptorProfile,
    ));
  }

  if (url.pathname === "/v1/relay/gateways") {
    if (request.method !== "GET") return methodNotAllowed(["GET"]);
    const startedAt = Date.now();
    const operationId = crypto.randomUUID();
    console.log(JSON.stringify({ code: "relay.gateway_list.started", operationId }));
    try {
      const gateways = await account.listGateways(accountId);
      const statuses = await Promise.allSettled(
        gateways.map((gateway) =>
          env.GATEWAY_RELAY.getByName(gateway.gatewayId).getListStatus(gateway),
        ),
      );
      const available: GatewayStatus[] = [];
      let rejectedCount = 0;
      for (const result of statuses) {
        if (result.status === "rejected") {
          rejectedCount += 1;
          // An unreadable/paused/prepared gateway is not deletion evidence.
          // Its admission checks remain fail-closed; other account routes can
          // still be observed without mutating this gateway's registration.
          console.log(JSON.stringify({
            code: "relay.gateway_list.degraded",
            errorType: "GatewayStatusError",
            errorCode: "gateway_status_unavailable",
            count: 1,
            operationId,
          }));
        } else if (result.value.kind === "available") {
          available.push(result.value.status);
        } else console.log(JSON.stringify({
          code: "relay.gateway_list.degraded",
          errorType: "GatewayGone",
          errorCode: result.value.reason,
          count: 1,
          operationId,
        }));
      }
      const lifecycle = await account.getIssuanceLifecycle(accountId);
      const headers = lifecycle.state === "ACTIVE"
        ? { etag: quoteEtag(lifecycle.accountGeneration) }
        : undefined;
      console.log(JSON.stringify({
        code: "relay.gateway_list.ok",
        operationId,
        count: available.length,
        omittedCount: statuses.length - available.length,
        elapsedMs: Date.now() - startedAt,
      }));
      const rows = available.map(appGatewayStatus);
      // Only a rejected status read leaves the list incomplete; a gone
      // gateway was read successfully. A full list keeps the exact
      // `{ gateways }` body that app builds before 1.5.249 require.
      return json(
        rejectedCount > 0 ? { gateways: rows, complete: false } : { gateways: rows },
        200,
        headers,
      );
    } catch (error) {
      console.log(JSON.stringify({
        code: "relay.gateway_list.failed",
        errorType: "GatewayListError",
        errorCode: "gateway_list_failed",
        operationId,
        elapsedMs: Date.now() - startedAt,
      }));
      return mapError(error);
    }
  }

  const match = /^\/v1\/relay\/gateways\/([^/]+)(?:\/(.*))?$/.exec(url.pathname);
  if (match === null) return notFound();
  const gatewayId = match[1] ?? "";
  const suffix = match[2] ?? "";
  if (!isGatewayId(gatewayId)) return notFound();
  if (suffix === "" && request.method === "DELETE") {
    const deletion = await account.getGatewayForDeletion(accountId, gatewayId);
    if (deletion === null) return empty(204);
    return deleteGateway(
      env,
      deletion,
      testHooks.deletionFailureAfter?.(request),
    );
  }
  const cleanupAccess = request.method === "DELETE" && /^devices\/[^/]+(?:\/push-token)?$/.test(suffix);
  const access = cleanupAccess
    ? await account.getGatewayForDeletion(accountId, gatewayId)
    : await account.getActiveGateway(accountId, gatewayId);
  if (access === null) return notFound();
  const gateway = env.GATEWAY_RELAY.getByName(gatewayId);

  try {
    const applyGrant = async () => gateway.applyCloudGrant(access, await requestRelayGrant(request, env));
    if (request.method === "POST" && ["messages", "media", "devices"].includes(suffix)) await applyGrant();
    if (suffix === "server-alerts") {
      if (request.method !== "PUT") return methodNotAllowed(["PUT"]);
      const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
      if (!body.ok) return jsonError(body.code, body.status);
      const value = body.value;
      if (!hasExactKeys(value, ["deviceId", "enabled", "quietTimeZone", "mutedUntil"]) || !isUuid(value.deviceId) || typeof value.enabled !== "boolean" ||
        !(value.quietTimeZone === null || typeof value.quietTimeZone === "string") || !Number.isSafeInteger(value.mutedUntil)) return jsonError("invalid_request", 422);
      if (value.enabled) await applyGrant();
      await gateway.configureServerAlerts(gatewayId, { id: value.deviceId, alertEntitled: value.enabled, ...(value.quietTimeZone ? { quietTimeZone: value.quietTimeZone as string } : {}) }, value.mutedUntil as number);
      return empty(204);
    }
    if (protocolVersion === 3) {
      const response = await handleConversationAppRoute(request,env,access,suffix,readJsonObject,
        async (input) => (await readBoundedBody(input,0)).ok, applyGrant);
      if (response !== null) return response;
    }
    if (suffix === "") {
      if (request.method === "GET") {
        return json(appGatewayStatus(await gateway.getStatus(access)), 200, {
          etag: quoteEtag(access.accountGeneration),
        });
      }
      return methodNotAllowed(["GET", "DELETE"]);
    }
    if (suffix === "channels") {
      if (request.method === "GET") {
        const topologyRequested = [
          "deviceId",
          "deviceGeneration",
          "capabilityRevision",
        ].some((key) => url.searchParams.has(key));
        if (topologyRequested) {
          if (protocolVersion !== 2 || !hasExactRichRequestQuery(url)) {
            return jsonError("invalid_request", 422);
          }
          const acceptance = acceptedV2Capabilities(url);
          if (!acceptance.ok) {
            return jsonError(acceptance.code, acceptance.status);
          }
          const profile = parseRichProfileQuery(url);
          if (profile === null) return jsonError("invalid_request", 422);
          return json(await gateway.listChannelsV2({
            ...access,
            ...profile,
            acceptedCapabilities: [...acceptance.capabilities],
          }));
        }
        return json({ channels: await gateway.listChannels(access) });
      }
      if (request.method === "POST") {
        const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
        if (!body.ok) return jsonError(body.code, body.status);
        const ensureRoot = hasExactKeys(body.value, ["ensureUsableRoot"]) &&
          body.value.ensureUsableRoot === true;
        if (!ensureRoot && !hasExactKeys(body.value, ["displayName"])) {
          return jsonError("invalid_request", 422);
        }
        return json(
          await gateway.createChannel({
            ...access,
            displayName: ensureRoot ? "Hermes" : body.value.displayName as string,
            ...(ensureRoot ? { ensureUsableRoot: true } : {}),
          }),
          201,
        );
      }
      return methodNotAllowed(["GET", "POST"]);
    }
    const channelMatch = /^channels\/([^/]+)$/.exec(suffix);
    if (channelMatch !== null) {
      const channelId = channelMatch[1] ?? "";
      if (!isUuid(channelId)) return notFound();
      if (request.method === "PATCH") {
        const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
        if (!body.ok) return jsonError(body.code, body.status);
        if (!isChannelPatch(body.value)) return jsonError("invalid_request", 422);
        const channel = await gateway.patchChannel({
          ...access,
          channelId,
          ...body.value,
        });
        return channel === null ? notFound() : json(channel);
      }
      if (request.method === "DELETE") {
        return (await gateway.deleteChannel({ ...access, channelId }))
          ? empty(204)
          : notFound();
      }
      return methodNotAllowed(["PATCH", "DELETE"]);
    }
    if (suffix === "messages") {
      if (request.method !== "POST") return methodNotAllowed(["POST"]);
      const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
      if (!body.ok) return jsonError(body.code, body.status);
      if (!hasExactKeys(body.value, ["channelId", "clientMessageId", "text"])) {
        return jsonError("invalid_request", 422);
      }
      return json(
        await gateway.submitUserMessage({
          ...access,
          channelId: body.value.channelId as string,
          clientMessageId: body.value.clientMessageId as string,
          text: body.value.text as string,
        }),
        201,
      );
    }
    if (suffix === "actions") {
      if (request.method !== "POST") return methodNotAllowed(["POST"]);
      const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
      if (!body.ok) return jsonError(body.code, body.status);
      if ((body.value.type === "answer_prompt" || body.value.type === "stop_run") &&
          (!hasExactRichRequestQuery(url) || url.searchParams.get("protocolVersion") !== "2")) {
        return jsonError("invalid_request", 422);
      }
      if (url.searchParams.get("protocolVersion") !== "2") {
        return unsupportedProtocolVersion();
      }
      const acceptance = acceptedV2Capabilities(url);
      if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      if (
        typeof body.value.type === "string" &&
        body.value.type !== "send_text" &&
        body.value.type !== "send_reply" &&
        body.value.type !== "send_media" &&
        body.value.type !== "answer_prompt" &&
        body.value.type !== "stop_run"
      ) {
        return jsonError("unsupported_action", 422);
      }
      if (body.value.type !== "stop_run") await applyGrant();
      if (isAnswerPromptAction(body.value) || isStopRunAction(body.value)) {
        if (!hasExactRichRequestQuery(url)) return jsonError("invalid_request", 422);
        const profile = parseRichProfileQuery(url);
        if (profile === null) return jsonError("invalid_request", 422);
        const admission = { ...access, ...profile, acceptedCapabilities: [...acceptance.capabilities] };
        return json(isAnswerPromptAction(body.value)
          ? await gateway.submitPromptAnswer({ ...admission, ...body.value })
          : await gateway.requestLiveStop({ ...admission, ...body.value }), 202);
      }
      if (isSendMediaAction(body.value)) {
        if (!hasExactRichRequestQuery(url)) {
          return jsonError("invalid_request", 422);
        }
        const profile = parseRichProfileQuery(url);
        if (profile === null) return jsonError("invalid_request", 422);
        const result = await gateway.submitUserMedia({
          ...access,
          ...profile,
          acceptedCapabilities: [...acceptance.capabilities],
          action: body.value,
        });
        return json(result, 201);
      }
      if (isSendReplyAction(body.value)) {
        if (!hasExactRichRequestQuery(url)) {
          return jsonError("invalid_request", 422);
        }
        const profile = parseRichProfileQuery(url);
        if (profile === null) return jsonError("invalid_request", 422);
        const result = await gateway.submitUserReply({
          ...access,
          channelId: body.value.channelId,
          clientMessageId: body.value.clientMessageId,
          replyToMessageId: body.value.replyToMessageId,
          text: body.value.text,
          deviceId: profile.deviceId,
          deviceGeneration: profile.deviceGeneration,
          capabilityRevision: profile.capabilityRevision,
          acceptedCapabilities: [...acceptance.capabilities],
        });
        return json(
          { protocolVersion: 2, type: "message_accepted", ...result },
          201,
        );
      }
      if (!isSendTextAction(body.value)) {
        return jsonError("invalid_request", 422);
      }
      let textProfile: ReturnType<typeof parseRichProfileQuery> | undefined;
      if (["deviceId", "deviceGeneration", "capabilityRevision"].some(key => url.searchParams.has(key))) {
        if (!hasExactRichRequestQuery(url)) return jsonError("invalid_request", 422);
        textProfile = parseRichProfileQuery(url);
        if (textProfile === null) return jsonError("invalid_request", 422);
      }
      const result = await gateway.submitUserMessage({
        ...access,
        ...(textProfile === undefined ? {} : { ...textProfile, acceptedCapabilities: [...acceptance.capabilities] }),
        channelId: body.value.channelId,
        clientMessageId: body.value.clientMessageId,
        text: body.value.text,
      });
      return json(
        { protocolVersion: 2, type: "message_accepted", ...result },
        201,
      );
    }
    if (suffix === "events") {
      if (request.method !== "GET") return methodNotAllowed(["GET"]);
      const deviceId = url.searchParams.get("deviceId");
      const after = parseBoundedInteger(url.searchParams.get("after"), 0, 0);
      const limit = parseBoundedInteger(url.searchParams.get("limit"), 50, 1, 100);
      if (!isUuid(deviceId) || after === null || limit === null) {
        return jsonError("invalid_request", 422);
      }
      if (protocolVersion === 2) {
        const acceptance = acceptedV2Capabilities(url);
        if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
        const deviceGeneration = url.searchParams.get("deviceGeneration");
        if (!isUuid(deviceGeneration)) return jsonError("invalid_request", 422);
        const optionalRequested = requestedOptionalCapabilities(
          acceptance.capabilities,
        ).length > 0;
        const capabilityRevision = optionalRequested
          ? parseCapabilityRevisionQuery(url)
          : undefined;
        if (optionalRequested && capabilityRevision === null) {
          return jsonError("invalid_request", 422);
        }
        return json(
          await gateway.readEventsV2({
            ...access,
            deviceId,
            deviceGeneration,
            afterCursor: after,
            limit,
            acceptedCapabilities: [...acceptance.capabilities],
            capabilityRevision: capabilityRevision ?? undefined,
          }),
        );
      }
      return json(
        await gateway.readEvents({
          ...access,
          deviceId,
          afterCursor: after,
          limit,
        }),
      );
    }
    if (suffix === "data-key-versions") {
      if (request.method !== "GET") return methodNotAllowed(["GET"]);
      return json({ versions: await gateway.listDataKeyVersions(access) });
    }
    if (suffix === "data-key-version-purposes") {
      if (request.method !== "GET") return methodNotAllowed(["GET"]);
      return json({ purposes: await gateway.listDataKeyPurposeVersions(access) });
    }
    if (suffix === "media") {
      if (request.method !== "POST") return methodNotAllowed(["POST"]);
      if (protocolVersion !== 2 || !hasExactRichRequestQuery(url)) {
        return jsonError("invalid_request", 422);
      }
      const acceptance = acceptedV2Capabilities(url);
      if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      const profile = parseRichProfileQuery(url);
      if (profile === null) return jsonError("invalid_request", 422);
      const uploaded = await gateway.uploadAppMedia({
        ...access,
        ...profile,
        acceptedCapabilities: [...acceptance.capabilities],
        media: parseAppMediaHeaders(request.headers),
        body: request.body,
      });
      return json(uploaded.status, uploaded.first ? 201 :
        mediaStatusHttp(uploaded.status).status,
        mediaStatusHttp(uploaded.status).headers);
    }
    const mediaActionMatch = /^media-actions\/([^/]+)$/.exec(suffix);
    if (mediaActionMatch !== null) {
      if (protocolVersion !== 2 || !hasExactRichRequestQuery(url)) {
        return jsonError("invalid_request", 422);
      }
      const acceptance = acceptedV2Capabilities(url);
      if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      const profile = parseRichProfileQuery(url);
      if (profile === null) return jsonError("invalid_request", 422);
      const admission = {
        ...access,
        ...profile,
        acceptedCapabilities: [...acceptance.capabilities],
        mediaActionId: mediaActionMatch[1] ?? "",
      };
      if (request.method === "GET") {
        const status = await gateway.getMediaActionStatus(admission);
        const http = mediaStatusHttp(status);
        return json(status, http.status, http.headers);
      }
      if (request.method === "DELETE") {
        // The edge may expose a zero-byte HTTP body as a stream, including
        // DELETE from shipped Dart clients. Validate bytes, not stream presence.
        const body = await readBoundedBody(request, 0);
        if (!body.ok) return jsonError("invalid_request", 422);
        const result = await gateway.cancelMediaAction(admission);
        return result === "cancelled" ? empty(204) : empty(202, {
          "retry-after": "1",
        });
      }
      return methodNotAllowed(["GET", "DELETE"]);
    }
    const mediaDownloadMatch = /^media\/([^/]+)$/.exec(suffix);
    if (mediaDownloadMatch !== null) {
      if (request.method !== "GET") return methodNotAllowed(["GET"]);
      if (protocolVersion !== 2 || !hasExactMediaDownloadQuery(url)) {
        return jsonError("invalid_request", 422);
      }
      const acceptance = acceptedV2Capabilities(url);
      if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      const profile = parseRichProfileQuery(url);
      const eventId = url.searchParams.get("eventId");
      if (profile === null || !isUuid(eventId)) {
        return jsonError("invalid_request", 422);
      }
      if (request.headers.has("range")) {
        return jsonError("range_not_supported", 416);
      }
      const mediaId = mediaDownloadMatch[1] ?? "";
      if (!isUuid(mediaId)) return jsonError("media_not_found", 404);
      const internalPath = `/v1/media-internal/${mediaId}/${eventId}`;
      const internalExpires = Math.floor(Date.now() / 1_000) +
        INTERNAL_PROOF_TTL_SECONDS;
      const proofInput = {
        accountId,
        accountGeneration: access.accountGeneration,
        gatewayId,
        gatewayGeneration: access.gatewayGeneration,
        deviceId: profile.deviceId,
        deviceGeneration: profile.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
        acceptedCapabilities: acceptance.capabilities,
        method: "GET",
        path: internalPath,
        expiresAt: internalExpires,
      };
      const proof = await signRichInternalProof(proofInput, env);
      const forwarded = new Request(`https://gateway.internal${internalPath}`, {
        method: "GET",
        headers: {
          "x-unbound-account-id": accountId,
          "x-unbound-account-generation": access.accountGeneration,
          "x-unbound-gateway-id": gatewayId,
          "x-unbound-gateway-generation": access.gatewayGeneration,
          "x-unbound-device-id": profile.deviceId,
          "x-unbound-app-protocol": "rich",
          "x-unbound-device-generation": profile.deviceGeneration,
          "x-unbound-capability-revision": String(profile.capabilityRevision),
          "x-unbound-accepted-capabilities":
            acceptance.capabilities.join(","),
          "x-unbound-relay-internal-expires": String(internalExpires),
          "x-unbound-relay-internal-proof": proof,
        },
        signal: request.signal,
      });
      return gateway.fetch(forwarded);
    }
    if (suffix === "live") {
      if (request.method !== "GET") return methodNotAllowed(["GET"]);
      if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
        return jsonError("websocket_required", 426);
      }
      const deviceId = url.searchParams.get("deviceId");
      if (!isUuid(deviceId)) return jsonError("invalid_request", 422);
      const liveAcceptance = protocolVersion === 2
        ? acceptedV2Capabilities(url)
        : null;
      if (liveAcceptance !== null && !liveAcceptance.ok) {
        return jsonError(liveAcceptance.code, liveAcceptance.status);
      }
      const richProfileFieldsPresent =
        url.searchParams.has("deviceGeneration") ||
        url.searchParams.has("capabilityRevision");
      const richCapabilitiesRequested = liveAcceptance?.ok === true &&
        requestedOptionalCapabilities(liveAcceptance.capabilities).length > 0;
      const richRequested = richCapabilitiesRequested || richProfileFieldsPresent;
      const richProfile = richRequested ? parseRichProfileQuery(url) : null;
      if (
        richRequested &&
        (!richCapabilitiesRequested ||
          !hasExactRichRequestQuery(url) ||
          richProfile === null)
      ) {
        return jsonError("invalid_request", 422);
      }
      const internalExpires = Math.floor(Date.now() / 1_000) +
        INTERNAL_PROOF_TTL_SECONDS;
      const proofInput = {
          accountId,
          accountGeneration: access.accountGeneration,
          gatewayId,
          gatewayGeneration: access.gatewayGeneration,
          deviceId,
          method: "GET",
          path: "/v1/live-internal",
          expiresAt: internalExpires,
        };
      const exactProof = richProfile === null || liveAcceptance?.ok !== true
        ? await signInternalProof(proofInput, env)
        : await signRichInternalProof({
            ...proofInput,
            deviceGeneration: richProfile.deviceGeneration,
            capabilityRevision: richProfile.capabilityRevision,
            acceptedCapabilities: liveAcceptance.capabilities,
          }, env);
      const forwarded = new Request("https://gateway.internal/v1/live-internal", {
        headers: {
          upgrade: "websocket",
          "x-unbound-account-id": accountId,
          "x-unbound-account-generation": access.accountGeneration,
          "x-unbound-gateway-id": gatewayId,
          "x-unbound-gateway-generation": access.gatewayGeneration,
          "x-unbound-device-id": deviceId,
          "x-unbound-relay-internal-expires": String(internalExpires),
          "x-unbound-relay-internal-proof": exactProof,
          ...(richProfile === null || liveAcceptance?.ok !== true
            ? {}
            : {
                "x-unbound-app-protocol": "rich",
                "x-unbound-device-generation": richProfile.deviceGeneration,
                "x-unbound-capability-revision": String(
                  richProfile.capabilityRevision,
                ),
                "x-unbound-accepted-capabilities":
                  liveAcceptance.capabilities.join(","),
              }),
        },
      });
      return gateway.fetch(forwarded);
    }
    if (suffix === "devices") {
      if (request.method !== "POST") return methodNotAllowed(["POST"]);
      if (protocolVersion === 2) {
        const acceptance = acceptedV2Capabilities(url);
        if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      }
      const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
      if (!body.ok) return jsonError(body.code, body.status);
      if (!hasExactKeys(body.value, ["deviceId"])) {
        return jsonError("invalid_request", 422);
      }
      const registered = await gateway.registerDevice({
        ...access,
        deviceId: body.value.deviceId as string,
      });
      return protocolVersion === 2
        ? json({ protocolVersion: 2, ...registered }, 201)
        : json(
            {
              deviceId: registered.deviceId,
              createdAt: registered.createdAt,
            },
            201,
          );
    }
    const capabilityProfileMatch =
      /^devices\/([^/]+)\/capability-profile$/.exec(suffix);
    if (capabilityProfileMatch !== null) {
      if (protocolVersion !== 2) return unsupportedProtocolVersion();
      const deviceId = capabilityProfileMatch[1] ?? "";
      if (!isUuid(deviceId)) return notFound();
      const acceptance = acceptedV2Capabilities(url);
      if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      if (request.method === "GET") {
        if (!hasExactQueryKeys(url, [
          "accept",
          "deviceGeneration",
          "protocolVersion",
        ])) {
          return jsonError("invalid_request", 422);
        }
        const deviceGeneration = url.searchParams.get("deviceGeneration");
        if (!isUuid(deviceGeneration)) return jsonError("invalid_request", 422);
        return json({
          protocolVersion: 2,
          ...await gateway.getCapabilityProfile({
            ...access,
            deviceId,
            deviceGeneration,
            acceptedCapabilities: [...acceptance.capabilities],
          }),
        });
      }
      if (request.method === "PUT") {
        if (!hasExactQueryKeys(url, ["accept", "protocolVersion"])) {
          return jsonError("invalid_request", 422);
        }
        const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
        if (!body.ok) return jsonError(body.code, body.status);
        if (!hasExactKeys(body.value, [
          "capabilities",
          "deviceGeneration",
          "expectedRevision",
        ])) {
          return jsonError("invalid_request", 422);
        }
        const deviceGeneration = body.value.deviceGeneration;
        if (!isUuid(deviceGeneration)) return jsonError("invalid_request", 422);
        const capabilities = validateOptionalCapabilities(
          body.value.capabilities,
        );
        const acceptedSet = new Set(acceptance.capabilities);
        if (capabilities.some((name) => !acceptedSet.has(name))) {
          return jsonError("invalid_capabilities", 422);
        }
        return json({
          protocolVersion: 2,
          ...await gateway.putCapabilityProfile({
            ...access,
            deviceId,
            deviceGeneration,
            expectedRevision: body.value.expectedRevision as number,
            capabilities,
          }),
        });
      }
      return methodNotAllowed(["GET", "PUT"]);
    }
    const mediaContextMatch = /^devices\/([^/]+)\/media-context$/.exec(suffix);
    if (mediaContextMatch !== null) {
      if (request.method !== "GET") return methodNotAllowed(["GET"]);
      if (protocolVersion !== 2 || !hasExactMediaContextQuery(url)) {
        return jsonError("invalid_request", 422);
      }
      const acceptance = acceptedV2Capabilities(url);
      if (!acceptance.ok) return jsonError(acceptance.code, acceptance.status);
      const deviceId = mediaContextMatch[1] ?? "";
      const deviceGeneration = url.searchParams.get("deviceGeneration");
      const capabilityRevision = parseCapabilityRevisionQuery(url);
      if (!isUuid(deviceId) || !isUuid(deviceGeneration) ||
          capabilityRevision === null) {
        return jsonError("invalid_request", 422);
      }
      return json(await gateway.getMediaContext({
        ...access,
        deviceId,
        deviceGeneration,
        capabilityRevision,
        acceptedCapabilities: [...acceptance.capabilities],
      }), 200, { "cache-control": "no-store" });
    }
    const deviceMatch = /^devices\/([^/]+)$/.exec(suffix);
    if (deviceMatch !== null) {
      if (request.method !== "DELETE") return methodNotAllowed(["DELETE"]);
      const deviceId = deviceMatch[1] ?? "";
      if (!isUuid(deviceId)) return notFound();
      return (await gateway.deleteDevice({ ...access, deviceId }))
        ? empty(204)
        : notFound();
    }
    const pushTokenMatch = /^devices\/([^/]+)\/push-token$/.exec(suffix);
    if (pushTokenMatch !== null) {
      const deviceId = pushTokenMatch[1] ?? "";
      if (!isUuid(deviceId)) return notFound();
      if (request.method === "PUT") {
        const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
        if (!body.ok) return jsonError(body.code, body.status);
        const legacy = hasExactKeys(body.value, ["provider", "token"]);
        const apns = body.value.provider === "apns" &&
          hasExactKeys(body.value, ["provider", "token", "environment", "topic"]);
        if (!legacy && !apns) {
          return jsonError("invalid_request", 422);
        }
        await gateway.registerPushToken({
          ...access,
          deviceId,
          provider: body.value.provider as string,
          token: body.value.token as string,
          ...(apns ? { environment: body.value.environment as string, topic: body.value.topic as string } : {}),
        });
        return empty(204);
      }
      if (request.method === "DELETE") {
        const body = await readOptionalEmptyJsonObject(request);
        if (!body.ok) return jsonError(body.code, body.status);
        if (!hasExactKeys(body.value, [])) {
          return jsonError("invalid_request", 422);
        }
        await gateway.revokePushToken({ ...access, deviceId });
        return empty(204);
      }
      return methodNotAllowed(["PUT", "DELETE"]);
    }
    const ackMatch = /^devices\/([^/]+)\/ack$/.exec(suffix);
    if (ackMatch !== null) {
      if (request.method !== "POST") return methodNotAllowed(["POST"]);
      const deviceId = ackMatch[1] ?? "";
      if (!isUuid(deviceId)) return notFound();
      const profileAckQuery = protocolVersion === 2 &&
        url.searchParams.has("capabilityRevision");
      const ackAcceptance = protocolVersion === 2
        ? acceptedV2Capabilities(url)
        : null;
      if (ackAcceptance !== null && !ackAcceptance.ok) {
        return jsonError(ackAcceptance.code, ackAcceptance.status);
      }
      const validAckQuery = protocolVersion === 1 ||
        hasExactQueryKeys(
          url,
          profileAckQuery
            ? [
                "accept",
                "capabilityRevision",
                "deviceGeneration",
                "protocolVersion",
              ]
            : [
                ...(url.searchParams.has("accept") ? ["accept"] : []),
                "deviceGeneration",
                "protocolVersion",
              ],
        );
      if (!validAckQuery) return jsonError("invalid_request", 422);
      const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
      if (!body.ok) return jsonError(body.code, body.status);
      const hasMediaDispositions = Object.hasOwn(
        body.value,
        "mediaDispositions",
      );
      if (!hasExactKeys(body.value, ["throughCursor"]) &&
          !(protocolVersion === 2 && hasExactKeys(
            body.value,
            ["mediaDispositions", "throughCursor"],
          ))) {
        return jsonError("invalid_request", 422);
      }
      if (hasMediaDispositions &&
          (!Array.isArray(body.value.mediaDispositions) ||
            body.value.mediaDispositions.length === 0 ||
            !profileAckQuery)) {
        return jsonError("invalid_request", 422);
      }
      const deviceGeneration = protocolVersion === 2
        ? url.searchParams.get("deviceGeneration") ?? undefined
        : undefined;
      if (protocolVersion === 2 && !isUuid(deviceGeneration ?? null)) {
        return jsonError("invalid_request", 422);
      }
      const capabilityRevision = profileAckQuery
        ? parseCapabilityRevisionQuery(url)
        : undefined;
      if (profileAckQuery && capabilityRevision === null) {
        return jsonError("invalid_request", 422);
      }
      const acknowledged = await gateway.acknowledge({
        ...access,
        deviceId,
        throughCursor: body.value.throughCursor as number,
        deviceGeneration,
        capabilityRevision: capabilityRevision ?? undefined,
        acceptedCapabilities: ackAcceptance?.ok === true
          ? [...ackAcceptance.capabilities]
          : undefined,
        mediaDispositions: body.value.mediaDispositions as
          | MediaDispositionInput[]
          | undefined,
      });
      return protocolVersion === 2
        ? json({ protocolVersion: 2, ...acknowledged })
        : json({ throughCursor: acknowledged.throughCursor });
    }
    return notFound();
  } catch (error) {
    const code=error instanceof Error ? error.message : "";
    if (protocolVersion === 3 && code.endsWith("_quota_exceeded")) return v3QuotaExceeded(code);
    return mapError(error);
  }
}

async function issueEnrollmentToken(
  request: Request,
  env: Env,
  accountId: string,
  failureAfter?: EnrollmentFailureStep,
): Promise<Response> {
  const body = await readOptionalEmptyJsonObject(request);
  if (!body.ok) return jsonError(body.code, body.status);
  if (!hasExactKeys(body.value, [])) return jsonError("invalid_request", 422);
  const serviceGrant = await requestRelayGrant(request, env);
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const id = env.ENROLLMENT_TOKEN.newUniqueId();
  const tokenGeneration = crypto.randomUUID();
  let reservation:
    | Awaited<ReturnType<typeof account.reserveEnrollment>>
    | undefined;
  let reservationResponseLost = false;
  let observedLifecycle: Awaited<
    ReturnType<typeof account.getIssuanceLifecycle>
  >;
  try {
    observedLifecycle = await account.getIssuanceLifecycle(accountId);
  } catch (error) {
    void error;
    return unavailable();
  }
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const candidate = await account.reserveEnrollment({
        serviceGrant,
        accountId,
        tokenDoId: id.toString(),
        tokenGeneration,
        expiresInSeconds: ENROLLMENT_TTL_SECONDS,
        observedLifecycle,
      });
      if (
        candidate.ok &&
        failureAfter === "reserve_account" &&
        !reservationResponseLost
      ) {
        reservationResponseLost = true;
        throw new Error("test_injected_lost_response");
      }
      if (!candidate.ok && candidate.code === "account_lifecycle_changed") {
        reservation = candidate;
        break;
      }
      reservation = candidate;
      break;
    } catch (error) {
      void error;
    }
  }
  if (reservation === undefined) return unavailable();
  if (!reservation.ok) {
    if (reservation.code === "rate_limited") {
      return rateLimited(reservation.retryAfter ?? 1);
    }
    return jsonError(reservation.code, reservation.code === "cloud_binding_quota_exceeded" ? 429 : 409);
  }
  const token = env.ENROLLMENT_TOKEN.get(id);
  let issued: Awaited<ReturnType<typeof token.issue>> | undefined;
  let issueResponseLost = false;
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const candidate = await token.issue({
        serviceGrant,
        accountId: reservation.accountId,
        accountGeneration: reservation.accountGeneration,
        reservationId: reservation.reservationId,
        tokenDoId: reservation.tokenDoId,
        tokenGeneration: reservation.tokenGeneration,
        expiresInSeconds: ENROLLMENT_TTL_SECONDS,
      });
      if (failureAfter === "issue_token" && !issueResponseLost) {
        issueResponseLost = true;
        throw new Error("test_injected_lost_response");
      }
      issued = candidate;
      break;
    } catch (error) {
      void error;
    }
  }
  return issued === undefined
    ? unavailable()
    : json(issued, 201, {
        etag: quoteEtag(reservation.accountGeneration),
      });
}

async function readOptionalEmptyJsonObject(
  request: Request,
): Promise<JsonReadResult> {
  const body = await readBoundedBody(request, MAX_JSON_BODY_BYTES);
  if (!body.ok) return body;
  if (body.bytes.byteLength === 0) return { ok: true, value: {} };
  if (!hasJsonContentType(request)) {
    return { ok: false, status: 415, code: "unsupported_media_type" };
  }
  return decodeJsonObject(body.bytes);
}

/** A gateway that owes media can never be purged by the ordinary path, so the
 * deletion must refuse before it invalidates the token or tombstones the
 * directory — otherwise the gateway is bricked with nothing erased. Both
 * authorities are consulted: the account's sticky latch and the gateway's own
 * media tables. Anything but a positive verdict falls through to the
 * unchanged path.
 *
 * Both verdicts are returned rather than collapsed to a boolean so the caller
 * can tell which authority spoke; the "`media_proof_required` from either
 * authority wins" semantics live in `ordinaryDeletionOwesMedia`. */
interface OrdinaryDeletionMediaVerdicts {
  latch: OrdinaryMediaVerdict;
  gateway: OrdinaryMediaVerdict;
  /** The account's latched pair, to be passed DOWN to the gateway so it can
   * never mint an admission epoch the account would refuse for ever.
   * `undefined` means "this account cannot attest": the gateway must not
   * adopt anything. */
  expectedMedia?: TerminalMediaExpectation | null;
}

async function ordinaryDeletionMediaVerdicts(
  env: Env,
  access: GatewayAccess,
): Promise<OrdinaryDeletionMediaVerdicts> {
  const latch = await env.RELAY_ACCOUNT.getByName(access.accountId)
    .readOrdinaryGatewayMediaExpectation(access);
  return {
    latch: latch.verdict,
    expectedMedia: latch.expectedMedia,
    gateway: await env.GATEWAY_RELAY.getByName(access.gatewayId)
      .ordinaryPurgePreflight(access),
  };
}

function ordinaryDeletionOwesMedia(
  verdicts: OrdinaryDeletionMediaVerdicts,
): boolean {
  return verdicts.latch === "media_proof_required" ||
    verdicts.gateway === "media_proof_required";
}

function mediaProofRequired(): Response {
  return jsonError("media_proof_required", 409);
}

async function deleteGateway(
  env: Env,
  fence: ActivationFence,
  failureAfter?: DeletionFailureStep,
): Promise<Response> {
  const access = accessFromActivation(fence);
  const verdicts = await ordinaryDeletionMediaVerdicts(env, access);
  if (ordinaryDeletionOwesMedia(verdicts)) {
    return revokeGatewayWithMediaProof(env, fence, verdicts, failureAfter);
  }
  const directory = env.GATEWAY_DIRECTORY.getByName(fence.gatewayId);
  const gateway = env.GATEWAY_RELAY.getByName(fence.gatewayId);
  const account = env.RELAY_ACCOUNT.getByName(fence.accountId);
  let tokenId: DurableObjectId;
  try {
    tokenId = env.ENROLLMENT_TOKEN.idFromString(fence.tokenDoId);
  } catch (error) {
    void error;
    return unavailable();
  }
  if (!(await env.ENROLLMENT_TOKEN.get(tokenId).invalidate(fence))) {
    return unavailable();
  }
  failDeletionAfter(failureAfter, "invalidate_token");
  if (!(await account.markTokenTerminal(fence))) return unavailable();
  failDeletionAfter(failureAfter, "mark_token_terminal");
  if (!(await directory.tombstone(access))) return unavailable();
  failDeletionAfter(failureAfter, "tombstone_directory");
  if (!(await gateway.purge(access))) return unavailable();
  failDeletionAfter(failureAfter, "purge_gateway");
  if (!(await account.markGatewayTerminal(fence))) return unavailable();
  failDeletionAfter(failureAfter, "mark_gateway_terminal");
  return empty(204);
}

/** "Remove agent" for a gateway that owes media. The ordinary purge can never
 * erase it (`purge` refuses on any media row), and the account's latch can
 * never be cleared (`reservation_prepared_immutable`), so the only exit is the
 * same per-child terminal proof the account-wide purge produces — for this one
 * gateway, without touching the `terminal_account_deletions` singleton that
 * account deletion owns.
 *
 * Why the GATEWAY proof runs BEFORE the directory tombstone, the reverse of
 * `runTerminalPurgeRound`: for an account purge the account is already
 * terminal, so a directory tombstone written before a gateway proof that then
 * refuses costs nothing. Here the user still owns the gateway, so a directory
 * tombstone followed by a refused gateway proof would leave an agent that can
 * no longer connect while its data is still present — exactly the pre-PR11a
 * bricking bug, in a new shape. The gateway proof is the only step that can
 * legitimately refuse, so it goes first.
 *
 * It is NOT true that nothing irreversible happens before the gateway proof
 * returns: `prepareTerminalMediaProof` erases R2 payloads as it walks the
 * ledger and can still refuse at the end. The read-only resolvability probe
 * below narrows that window but does NOT close it. Precisely:
 *   - OBJECT-level permanent causes (a missing qualification, an orphan write,
 *     a wrong `admitted` flag, an unresolved control write, an object with no
 *     usable etag whose writer may still exist) are all decided by the probe,
 *     before the first byte is touched.
 *   - Most CHAIN-level causes are NOT. The probe decides the permanent case
 *     "the chain's media object row is gone"; `settledMediaChain` can only
 *     judge the rest once its object is FENCED, so a malformed marker chain is
 *     discovered mid-walk and still yields a 409 AFTER partial erasure.
 * A surviving agent can therefore still lose media to a repeating refusal;
 * closing that needs a fence-independent chain predicate this code does not
 * have. Do not restate this as "nothing is erased before a refusal". */
async function revokeGatewayWithMediaProof(
  env: Env,
  fence: ActivationFence,
  verdicts: OrdinaryDeletionMediaVerdicts,
  failureAfter?: DeletionFailureStep,
): Promise<Response> {
  const access = accessFromActivation(fence);
  // The operation id has to be stable across HTTP retries so a replayed proof
  // still matches the stored one. The activation id is a UUID by construction
  // and names exactly this gateway incarnation, so no new column is needed —
  // the same trick the enrollment token plays with its reservation id.
  const operationId = fence.activationId;
  if (!isUuid(operationId)) return unavailable();
  const deadlineAt = (): number => Date.now() + TERMINAL_CHILD_RPC_BUDGET_MS;
  const expectedMedia = verdicts.expectedMedia;
  let tokenId: DurableObjectId;
  try {
    tokenId = env.ENROLLMENT_TOKEN.idFromString(fence.tokenDoId);
  } catch (error) {
    void error;
    return unavailable();
  }
  const gateway = env.GATEWAY_RELAY.getByName(fence.gatewayId);
  // Read-only, before anything is erased: `prepareTerminalMediaProof` fences
  // objects and deletes links as it walks and can still refuse afterwards.
  // That is harmless for an account that is already terminal; here the agent
  // survives a refusal, so a permanently unprovable ledger must answer 409
  // with the gateway's media untouched rather than damage it once per attempt.
  try {
    if (!(await gateway.terminalMediaProofResolvable({
      ...access,
      expectedMedia,
    }))) return mediaProofRequired();
  } catch (error) {
    void error;
    return unavailable();
  }
  let gatewayProof: TerminalGatewayProof;
  try {
    gatewayProof = await gateway.purgeTerminal({
      ...access,
      operationId,
      deadlineAt: deadlineAt(),
      expectedMedia,
    });
  } catch (error) {
    void error;
    return unavailable();
  }
  // The untouched 409 is decided by the read-only probe. After fencing starts,
  // a conditional R2 failure or changed authority is retryable deletion debt;
  // report unavailable rather than claiming a side-effect-free refusal.
  if (gatewayProof.outcome === "UNQUALIFIED") return unavailable();
  // MISMATCH means the fence no longer describes this gateway; RETRY means the
  // object could not settle. Both are the 503 class the ordinary path uses.
  if (gatewayProof.outcome !== "VERIFIED") return unavailable();
  failDeletionAfter(failureAfter, "gateway_terminal_proof");
  let directoryProof: TerminalDirectoryProof;
  try {
    directoryProof = await env.GATEWAY_DIRECTORY.getByName(fence.gatewayId)
      .purgeTerminal({ ...access, operationId, deadlineAt: deadlineAt() });
  } catch (error) {
    void error;
    return unavailable();
  }
  if (directoryProof.outcome !== "VERIFIED" ||
      !directoryProof.directoryTombstoned) {
    return unavailable();
  }
  failDeletionAfter(failureAfter, "directory_terminal_proof");
  let recorded: OrdinaryGatewayRevokeResult;
  try {
    recorded = await env.RELAY_ACCOUNT.getByName(fence.accountId)
      .recordOrdinaryGatewayRevoke({ fence, directoryProof, gatewayProof });
  } catch (error) {
    void error;
    return unavailable();
  }
  // TERMINAL_FENCED: the account-wide terminal purge now owns this
  // reservation and will finish the job. MISMATCH: the fence moved.
  //
  // TERMINAL_FENCED is unreachable through HTTP: once the terminal singleton
  // exists, the account lifecycle gate answers `409 account_deleted` long
  // before this route looks up a gateway, so the branch is exercised by a
  // direct-RPC test instead. It stays because the RPC is public and the
  // account, not the route, is the authority on its own fence.
  if (recorded !== "RECORDED" && recorded !== "ALREADY_GONE") {
    return unavailable();
  }
  failDeletionAfter(failureAfter, "record_gateway_proof");
  // Last. The reservation is still present and now carries the verification,
  // so the token's own cleanup is what deletes it: one owner ends the token
  // and its reservation together, and no crash can orphan the token DO.
  if (!(await env.ENROLLMENT_TOKEN.get(tokenId).invalidate(fence))) {
    return unavailable();
  }
  failDeletionAfter(failureAfter, "revoke_invalidate_token");
  return empty(204);
}

async function purgeAccount(
  env: Env,
  accountId: string,
  expectedGeneration: string,
  failureAfter?: DeletionFailureStep,
): Promise<Response> {
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  try {
    // `beginDeletion` already moves the account to DELETING, so the media
    // pre-flight has to run before it, off a read-only preview of the same
    // gateway set.
    const preview = await account.previewOrdinaryAccountPurge(
      accountId,
      expectedGeneration,
    );
    if (preview.applicable) {
      if (preview.latched) return mediaProofRequired();
      for (const gateway of preview.gateways) {
        if (
          await env.GATEWAY_RELAY.getByName(gateway.gatewayId)
            .ordinaryPurgePreflight(accessFromActivation(gateway)) ===
            "media_proof_required"
        ) {
          return mediaProofRequired();
        }
      }
    }
    const deletion = await account.beginDeletion(accountId, expectedGeneration);
    if (deletion.state === "PRECONDITION_FAILED") return preconditionFailed();
    if (!deletion.exists || deletion.accountGeneration === undefined) {
      return empty(204);
    }
    for (const token of deletion.tokens) {
      let tokenId: DurableObjectId;
      try {
        tokenId = env.ENROLLMENT_TOKEN.idFromString(token.tokenDoId);
      } catch (error) {
        void error;
        return unavailable();
      }
      if (!(await env.ENROLLMENT_TOKEN.get(tokenId).invalidate(token))) {
        return unavailable();
      }
      failDeletionAfter(failureAfter, "invalidate_token");
      if (!(await account.markTokenTerminal(token))) return unavailable();
      failDeletionAfter(failureAfter, "mark_token_terminal");
    }
    for (const gateway of deletion.gateways) {
      const access = accessFromActivation(gateway);
      const directory = env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId);
      if (!(await directory.tombstone(access))) return unavailable();
      failDeletionAfter(failureAfter, "tombstone_directory");
      if (!(await env.GATEWAY_RELAY.getByName(gateway.gatewayId).purge(access))) {
        return unavailable();
      }
      failDeletionAfter(failureAfter, "purge_gateway");
      if (!(await account.markGatewayTerminal(gateway))) return unavailable();
      failDeletionAfter(failureAfter, "mark_gateway_terminal");
    }
    const remaining = await account.beginDeletion(accountId, expectedGeneration);
    if (remaining.state === "PRECONDITION_FAILED") return preconditionFailed();
    if (remaining.tokens.length !== 0 || remaining.gateways.length !== 0) {
      return unavailable();
    }
    if (
      !(await account.finishDeletion({
        accountId,
        accountGeneration: deletion.accountGeneration,
      }))
    ) {
      return unavailable();
    }
    return empty(204);
  } catch (error) {
    void error;
    return unavailable();
  }
}

async function purgeAccountService(
  request: Request,
  env: Env,
  accountId: string,
  failureAfter?: DeletionFailureStep,
): Promise<Response> {
  if (!isUuid(accountId)) return notFound();
  const guarded = await consumeAbuse(
    request,
    env,
    "service_delete_failure",
    SERVICE_DELETE_FAILURE_RATE_LIMIT,
    SERVICE_DELETE_FAILURE_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  const supplied = parseBearer(request.headers.get("authorization"));
  const valid = supplied !== null &&
    await constantTimeSecretEqual(supplied, env.RELAY_DELETION_TOKEN);
  if (!valid) return unauthorized();
  const expectedGeneration = parseIfMatch(request.headers.get("if-match"));
  if (expectedGeneration === null) return preconditionRequired();
  return purgeAccount(env, accountId, expectedGeneration, failureAfter);
}

async function beginTerminalPurgeService(
  request: Request,
  env: Env,
  accountId: string,
): Promise<Response> {
  const denied = await authorizeTerminalPurge(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId)) return notFound();
  if (new URL(request.url).search !== "") {
    return jsonError("invalid_request", 400);
  }
  const body = await readJsonObject(request, MAX_JSON_BODY_BYTES);
  if (!body.ok) return jsonError(body.code, body.status);
  const operationId = body.value.operation_id;
  if (!hasExactKeys(body.value, ["operation_id"]) || !isUuid(operationId)) {
    return jsonError("invalid_request", 400);
  }
  try {
    const result = await env.RELAY_ACCOUNT.getByName(accountId).beginTerminalPurge({
      accountId,
      operationId,
    });
    if (result.state === "MISMATCH") {
      return jsonError("terminal_operation_mismatch", 409);
    }
    return terminalPurgeResponse(result);
  } catch (error) {
    void error;
    return unavailable();
  }
}

async function readTerminalPurgeService(
  request: Request,
  env: Env,
  accountId: string,
  operationId: string,
): Promise<Response> {
  const denied = await authorizeTerminalPurge(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId) || !isUuid(operationId)) return notFound();
  const url = new URL(request.url);
  if (url.search !== "" || request.body !== null) {
    return jsonError("invalid_request", 400);
  }
  try {
    const result = await env.RELAY_ACCOUNT.getByName(accountId).readTerminalPurge({
      accountId,
      operationId,
    });
    if (result === null) return notFound();
    if (result.state === "MISMATCH") {
      return jsonError("terminal_operation_mismatch", 409);
    }
    return terminalPurgeResponse(result);
  } catch (error) {
    void error;
    return unavailable();
  }
}

/** Rejects anything the operator routes do not take: they are all bare
 * path-addressed calls with no query and no body. */
/** Operator routes take no query string and no body. On the real edge every
 * POST carries a body stream, empty or not, so an absent stream is not the only
 * acceptable shape: an empty stream is read (and cancelled) rather than trusted
 * from a content-length header a client may omit. */
async function operatorRequestShaped(request: Request): Promise<boolean> {
  if (new URL(request.url).search !== "") return false;
  if (request.body === null) return true;
  const reader = request.body.getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return true;
      if (value !== undefined && value.byteLength > 0) return false;
    }
  } catch {
    return false;
  } finally {
    await reader.cancel().catch(() => undefined);
  }
}

/** Operator-only expire-now drill for an enumerated synthetic subject.
 *
 * The allow-list is checked before any durable object is addressed, so a
 * refusal provably changes nothing, and an account nobody named is answered
 * exactly like a path that does not exist. */
async function expireNowService(
  request: Request,
  env: Env,
  accountId: string,
  gatewayId: string,
): Promise<Response> {
  const denied = await authorizeTerminalPurge(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId) || !isGatewayId(gatewayId)) return notFound();
  if (!(await operatorRequestShaped(request))) return jsonError("invalid_request", 400);
  if (!isDrillSubjectAccount(env, accountId)) return notFound();
  try {
    const access = await env.RELAY_ACCOUNT.getByName(accountId)
      .getActiveGateway(accountId, gatewayId);
    if (access === null) return notFound();
    return json(
      await env.GATEWAY_RELAY.getByName(gatewayId).operatorExpireNow(access),
    );
  } catch (error) {
    void error;
    return unavailable();
  }
}

/** Operator-only operational key retirement.
 *
 * It carries the deletion token and the deletion-failure bucket, exactly like
 * `expire-now`, but deliberately *not* the drill allow-list. The allow-list
 * exists because `expire-now` destroys retained content and must therefore be
 * confined to enumerated synthetic subjects; re-sealing destroys nothing,
 * changes no row's meaning, and is needed precisely on the real accounts whose
 * format-1 rows pin `RELAY_INTERNAL_KEY` in the deployment. Confining it to
 * drill subjects would make the retirement it exists to perform impossible.
 *
 * It mutates, so like `expire-now` it is absent from the ingress cleanup list
 * and a paused deployment refuses it before any object is addressed. */
async function retireLegacyKeysService(
  request: Request,
  env: Env,
  accountId: string,
  gatewayId: string,
): Promise<Response> {
  const denied = await authorizeOperatorRetire(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId) || !isGatewayId(gatewayId)) return notFound();
  if (!(await operatorRequestShaped(request))) return jsonError("invalid_request", 400);
  try {
    const access = await env.RELAY_ACCOUNT.getByName(accountId)
      .getActiveGateway(accountId, gatewayId);
    if (access === null) return notFound();
    return json(
      await env.GATEWAY_RELAY.getByName(gatewayId)
        .retireLegacyOperationalKeys({ kind: "gateway", ...access }),
    );
  } catch (error) {
    // A paused or quarantined deployment is refused at the ingress, before this
    // runs, so there is no reachable conflict arm here: an identity the gateway
    // does not recognise is the only refusal that is not simply unavailable.
    if (
      error instanceof Error && error.message === "operation_identity_mismatch"
    ) return notFound();
    return unavailable();
  }
}

/** Retirement carries the deletion token, like the purge routes, but not their
 * failure budget: it is a fleet-wide sweep, and sharing that bucket would both
 * refuse the sweep after ten gateways and spend the allowance a terminal purge
 * needs to make progress. Mirrors the split `authorizeOperatorRead` made. */
async function authorizeOperatorRetire(
  request: Request,
  env: Env,
): Promise<Response | null> {
  const guarded = await consumeAbuse(
    request,
    env,
    "operator_retire",
    OPERATOR_RETIRE_RATE_LIMIT,
    OPERATOR_RETIRE_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  const supplied = parseBearer(request.headers.get("authorization"));
  const valid = supplied !== null &&
    await constantTimeSecretEqual(supplied, env.RELAY_DELETION_TOKEN);
  return valid ? null : unauthorized();
}

/** Operator-only status readback. The app's own gateway status is unchanged;
 * the expiry horizons exist only behind the deletion token. */
async function operatorStatusService(
  request: Request,
  env: Env,
  accountId: string,
  gatewayId: string,
): Promise<Response> {
  const denied = await authorizeOperatorRead(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId) || !isGatewayId(gatewayId)) return notFound();
  if (!(await operatorRequestShaped(request))) return jsonError("invalid_request", 400);
  try {
    const access = await env.RELAY_ACCOUNT.getByName(accountId)
      .getActiveGateway(accountId, gatewayId);
    if (access === null) return notFound();
    return json(
      await env.GATEWAY_RELAY.getByName(gatewayId).operatorStatus(access),
    );
  } catch (error) {
    void error;
    return unavailable();
  }
}

async function inspectAccountService(
  request: Request,
  env: Env,
  accountId: string,
): Promise<Response> {
  const denied = await authorizeOperatorRead(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId)) return notFound();
  if (!(await operatorRequestShaped(request))) return jsonError("invalid_request", 400);
  try {
    const projection = await env.RELAY_ACCOUNT.getByName(accountId)
      .operatorInspect(accountId);
    return projection === null ? notFound() : json(projection);
  } catch (error) {
    void error;
    return unavailable();
  }
}

async function inspectGatewayService(
  request: Request,
  env: Env,
  accountId: string,
  gatewayId: string,
): Promise<Response> {
  const denied = await authorizeOperatorRead(request, env);
  if (denied !== null) return denied;
  if (!isUuid(accountId) || !isGatewayId(gatewayId)) return notFound();
  if (!(await operatorRequestShaped(request))) return jsonError("invalid_request", 400);
  try {
    // Addressed straight at the gateway: routing through the account object
    // would require it to admit the read, and admission is exactly what a
    // paused deployment withholds.
    const projection = await env.GATEWAY_RELAY.getByName(gatewayId)
      .operatorInspect({ accountId, gatewayId });
    return projection === null ? notFound() : json(projection);
  } catch (error) {
    void error;
    return unavailable();
  }
}

/** Read-only operator inspection carries the same token as the deletion saga
 * but not the same budget. Its own bucket keeps an operator polling a drill
 * from spending the failure allowance a terminal purge needs to make progress,
 * and keeps a burst of inspection from masking a purge that is failing. */
async function authorizeOperatorRead(
  request: Request,
  env: Env,
): Promise<Response | null> {
  const guarded = await consumeAbuse(
    request,
    env,
    "operator_read",
    OPERATOR_READ_RATE_LIMIT,
    OPERATOR_READ_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  const supplied = parseBearer(request.headers.get("authorization"));
  const valid = supplied !== null &&
    await constantTimeSecretEqual(supplied, env.RELAY_DELETION_TOKEN);
  return valid ? null : unauthorized();
}

async function authorizeTerminalPurge(
  request: Request,
  env: Env,
): Promise<Response | null> {
  const guarded = await consumeAbuse(
    request,
    env,
    "service_delete_failure",
    SERVICE_DELETE_FAILURE_RATE_LIMIT,
    SERVICE_DELETE_FAILURE_RATE_WINDOW_MS,
  );
  if (guarded !== null) return guarded;
  const supplied = parseBearer(request.headers.get("authorization"));
  const valid = supplied !== null &&
    await constantTimeSecretEqual(supplied, env.RELAY_DELETION_TOKEN);
  return valid ? null : unauthorized();
}

function terminalPurgeResponse(status: TerminalPurgeStatus): Response {
  if (status.state === "COMPLETED") {
    return json({
      account_id: status.accountId,
      operation_id: status.operationId,
      state: status.state,
      verified: status.verified,
      inventory_version: status.inventoryVersion,
      expected_token_count: status.expectedTokenCount,
      expected_gateway_count: status.expectedGatewayCount,
      started_at: status.startedAt,
      verified_at: status.verifiedAt,
      inventory_baseline_id: status.inventoryBaselineId,
      ...(status.inventoryVersion === 2 ? {
        account_generation: status.accountGeneration,
      } : {}),
    });
  }
  return json({
    account_id: status.accountId,
    operation_id: status.operationId,
    state: status.state,
    verified: status.verified,
    pending_reason: status.pendingReason,
    inventory_version: status.inventoryVersion,
    started_at: status.startedAt,
  }, 202, { "retry-after": "1" });
}

function accessFromActivation(input: ActivationFence): GatewayAccess {
  return {
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    gatewayId: input.gatewayId,
    gatewayGeneration: input.gatewayGeneration,
  };
}

function failDeletionAfter(
  requested: DeletionFailureStep | undefined,
  completed: DeletionFailureStep,
): void {
  if (requested === completed) throw new Error("test_injected_lost_response");
}

async function consumeAbuse(
  request: Request,
  env: Env,
  scope: AbuseRouteFamily,
  limit: number,
  windowMs: number,
  subject = request.headers.get("cf-connecting-ip"),
): Promise<Response | null> {
  limit = fallbackProxyPreAuthLimit(env, scope, subject, limit);
  const selection = selectAbuseBucketKeys(env);
  const names = await deriveAbuseBucketNames(
    selection,
    scope,
    subject,
  );
  if (!abuseBucketSelectionIsCurrent(selection, env)) return unavailable();
  // Every authority bucket consumes once, even if another denies or fails.
  // No rollback/retry: an ambiguous result may already have consumed its count.
  const outcomes = await Promise.allSettled(names.map(async (name) =>
    env.ABUSE_GUARD.getByName(name).consume({ limit, windowMs })
  ));
  if (!abuseBucketSelectionIsCurrent(selection, env)) return unavailable();
  let retryAfter = 0;
  for (const outcome of outcomes) {
    if (outcome.status !== "fulfilled") return unavailable();
    const result = outcome.value;
    if (
      result === null || typeof result !== "object" ||
      Object.keys(result).length !== 2 ||
      !Object.hasOwn(result, "allowed") || !Object.hasOwn(result, "retryAfter") ||
      typeof result.allowed !== "boolean" ||
      !Number.isSafeInteger(result.retryAfter) ||
      (result.allowed ? result.retryAfter !== 0 : result.retryAfter < 1)
    ) return unavailable();
    if (!result.allowed) retryAfter = Math.max(retryAfter, result.retryAfter);
  }
  return retryAfter === 0 ? null : rateLimited(retryAfter);
}

function parseIfMatch(value: string | null): string | null {
  const match = /^"([0-9a-f-]{36})"$/i.exec(value ?? "");
  const generation = match?.[1];
  return generation !== undefined && isUuid(generation) ? generation : null;
}

function quoteEtag(value: string): string {
  return `"${value}"`;
}

async function readJsonObject(
  request: Request,
  maximumBytes: number,
): Promise<JsonReadResult> {
  if (!hasJsonContentType(request)) {
    return { ok: false, status: 415, code: "unsupported_media_type" };
  }
  const body = await readBoundedBody(request, maximumBytes);
  return body.ok ? decodeJsonObject(body.bytes) : body;
}

function hasJsonContentType(request: Request): boolean {
  return /^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(
    request.headers.get("content-type") ?? "",
  );
}

async function readBoundedBody(
  request: Request,
  maximumBytes: number,
): Promise<BodyReadResult> {
  const declared = request.headers.get("content-length");
  let declaredLength: number | null = null;
  if (declared !== null) {
    const length = Number(declared);
    if (!Number.isSafeInteger(length) || length < 0 || length > maximumBytes) {
      return { ok: false, status: 413, code: "body_too_large" };
    }
    declaredLength = length;
  }
  if (request.body === null) {
    return declaredLength === null || declaredLength === 0
      ? { ok: true, bytes: new Uint8Array() }
      : { ok: false, status: 400, code: "invalid_request" };
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const result = await reader.read();
    if (result.done) break;
    if (result.value === undefined || result.value.byteLength === 0) continue;
    total += result.value.byteLength;
    if (total > maximumBytes) {
      await reader.cancel("body_too_large");
      return { ok: false, status: 413, code: "body_too_large" };
    }
    chunks.push(result.value);
  }
  if (declaredLength !== null && declaredLength !== total) {
    return { ok: false, status: 400, code: "invalid_request" };
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, bytes };
}

function decodeJsonObject(bytes: Uint8Array): JsonReadResult {
  let parsed: unknown;
  try {
    const text = new TextDecoder("utf-8", {
      fatal: true,
      ignoreBOM: false,
    }).decode(bytes);
    parsed = JSON.parse(text);
  } catch (error) {
    void error;
    return { ok: false, status: 400, code: "invalid_request" };
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { ok: false, status: 400, code: "invalid_request" };
  }
  return { ok: true, value: parsed as Record<string, unknown> };
}

function isChannelPatch(value: Record<string, unknown>): value is {
  displayName?: string;
  archived?: boolean;
  home?: boolean;
} {
  const keys = Object.keys(value);
  if (
    keys.length < 1 ||
    keys.some((key) => !["displayName", "archived", "home"].includes(key))
  ) {
    return false;
  }
  return (
    (value.displayName === undefined || typeof value.displayName === "string") &&
    (value.archived === undefined || typeof value.archived === "boolean") &&
    (value.home === undefined || typeof value.home === "boolean")
  );
}

function hasExactKeys(value: Record<string, unknown>, expected: string[]): boolean {
  const keys = Object.keys(value).sort();
  return keys.length === expected.length &&
    keys.every((key, index) => key === [...expected].sort()[index]);
}

function hasExactQueryKeys(url: URL, expected: readonly string[]): boolean {
  const keys = Array.from(url.searchParams.keys()).sort();
  const sorted = [...expected].sort();
  return keys.length === sorted.length &&
    keys.every((key, index) => key === sorted[index]) &&
    sorted.every((key) => url.searchParams.getAll(key).length === 1);
}

function hasExactRichRequestQuery(url: URL): boolean {
  return hasExactQueryKeys(url, [
    "accept",
    "capabilityRevision",
    "deviceGeneration",
    "deviceId",
    "protocolVersion",
  ]);
}

function hasExactMediaDownloadQuery(url: URL): boolean {
  return hasExactQueryKeys(url, [
    "accept",
    "capabilityRevision",
    "deviceGeneration",
    "deviceId",
    "eventId",
    "protocolVersion",
  ]);
}

function hasExactMediaContextQuery(url: URL): boolean {
  return hasExactQueryKeys(url, [
    "accept",
    "capabilityRevision",
    "deviceGeneration",
    "protocolVersion",
  ]);
}

function parseCapabilityRevisionQuery(url: URL): number | null {
  const values = url.searchParams.getAll("capabilityRevision");
  if (values.length !== 1 || !/^\d+$/.test(values[0] ?? "")) return null;
  try {
    return validateCapabilityRevision(Number(values[0]));
  } catch (error) {
    void error;
    return null;
  }
}

function parseRichProfileQuery(url: URL): {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
} | null {
  const deviceId = url.searchParams.get("deviceId");
  const deviceGeneration = url.searchParams.get("deviceGeneration");
  const capabilityRevision = parseCapabilityRevisionQuery(url);
  return isUuid(deviceId) &&
      isUuid(deviceGeneration) &&
      capabilityRevision !== null
    ? { deviceId, deviceGeneration, capabilityRevision }
    : null;
}

function parseBoundedInteger(
  value: string | null,
  fallback: number,
  minimum: number,
  maximum = Number.MAX_SAFE_INTEGER,
): number | null {
  if (value === null) return fallback;
  if (!/^\d+$/.test(value)) return null;
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed >= minimum && parsed <= maximum
    ? parsed
    : null;
}

type V2CapabilityResult =
  | { ok: true; capabilities: readonly AppProtocolCapability[] }
  | {
      ok: false;
      code: "invalid_request" | "unsupported_capabilities";
      status: 406 | 422;
    };

function acceptedV2Capabilities(url: URL): V2CapabilityResult {
  const acceptance = parseCapabilityAcceptance(
    url.searchParams.getAll("accept"),
  );
  if (acceptance === null) {
    return { ok: false, code: "invalid_request", status: 422 };
  }
  if (!offersFixedBaseV2(acceptance)) {
    return { ok: false, code: "unsupported_capabilities", status: 406 };
  }
  return { ok: true, capabilities: acceptance.accepted.filter(name => name !== "conversation_threads") };
}

function mapError(error: unknown): Response {
  const code = error instanceof Error ? error.message : "temporarily_unavailable";
  if (Object.hasOwn(cloudErrorStatuses, code)) {
    console.log(JSON.stringify({ code: "cloud.request.failed", errorType: "CloudPlanError", errorCode: code }));
    return jsonError(code, cloudErrorStatuses[code as keyof typeof cloudErrorStatuses]);
  }
  if (Object.hasOwn(conversationErrorStatuses,code)) return jsonError(code,conversationErrorStatuses[code as keyof typeof conversationErrorStatuses]);
  if (
    [
      "account_access_denied",
      "channel_not_found",
      "device_not_found",
      "ack_event_not_owned",
    ].includes(code)
  ) {
    return notFound();
  }
  if (["media_unavailable", "media_not_found", "media_action_not_found"]
      .includes(code)) return jsonError(code, 404);
  if (code === "media_action_expired") return jsonError(code, 410);
  if (code === "range_not_supported") return jsonError(code, 416);
  if (code === "content_length_required") return jsonError(code, 411);
  if (code === "media_too_large") return jsonError(code, 413);
  if (code === "unsupported_media_type") return jsonError(code, 415);
  if (code === "media_admission_busy") {
    return jsonError(code, 429, { "retry-after": "1" });
  }
  if (["media_sha256_mismatch", "media_body_length_mismatch"]
      .includes(code)) return jsonError(code, 422);
  if (code === "unsupported_action") return jsonError(code, 422);
  if (code.startsWith("invalid_")) return jsonError(code, 422);
  if (code === "unsupported_capabilities") {
    return jsonError(code, 406);
  }
  if (
    code.endsWith("_quota_exceeded") ||
    [
      "channel_archived",
      "parent_archived",
      "channel_has_children",
      "cursor_ahead",
      "device_generation_mismatch",
      "idempotency_conflict",
      "message_id_conflict",
      "stale_capability_profile",
      "capability_revision_exhausted",
      "reply_target_unavailable",
      "action_id_conflict",
      "prompt_already_answered",
      "prompt_unavailable",
      "hermes_not_connected",
      "stop_outcome_unknown",
      "media_action_conflict",
      "media_action_already_committed",
      "media_disposition_required",
    ].includes(code)
  ) {
    return jsonError(code, 409);
  }
  if (
    code === "content_decryption_failed" ||
    code === "retained_content_unavailable"
  ) {
    return jsonError("retained_content_unavailable", 503, { "retry-after": "1" });
  }
  return unavailable();
}

function verificationResponse(
  verification: Exclude<Awaited<ReturnType<AccountVerifier>>, { ok: true }>,
): Response {
  return jsonError(
    verification.code,
    verification.status,
    verification.retryAfter === undefined
      ? undefined
      : { "retry-after": String(verification.retryAfter) },
  );
}

function json(
  value: unknown,
  status = 200,
  headers?: Record<string, string>,
): Response {
  return Response.json(value, {
    status,
    headers: { "cache-control": "no-store", ...headers },
  });
}

function jsonError(
  code: string,
  status: number,
  headers?: Record<string, string>,
): Response {
  return json({ error: code }, status, headers);
}

function empty(status: number, headers?: Record<string, string>): Response {
  return new Response(null, {
    status,
    headers: { "cache-control": "no-store", ...headers },
  });
}

function unauthorized(): Response {
  return jsonError("unauthorized", 401);
}

function forbidden(): Response {
  return jsonError("forbidden", 403);
}

function unavailable(): Response {
  return jsonError("temporarily_unavailable", 503, { "retry-after": "1" });
}

function rateLimited(retryAfter: number): Response {
  return jsonError("rate_limited", 429, {
    "retry-after": String(Math.max(1, retryAfter)),
  });
}

// Shipped v3 apps retry a startup 429 at 1-16 s for as long as they run, but
// floor that wait at Retry-After. A device-count quota clears only when a
// device expires or is removed, so ask for five minutes. Other quotas can sit
// behind the user's own send, where the outbox would hold it just as long.
const DEVICE_COUNT_QUOTAS = new Set([
  "device_quota_exceeded",
  "device_record_quota_exceeded",
  "cloud_device_quota_exceeded",
]);
const DEVICE_COUNT_QUOTA_RETRY_AFTER_SECONDS = 300;

function v3QuotaExceeded(code: string): Response {
  return jsonError(
    code,
    429,
    DEVICE_COUNT_QUOTAS.has(code)
      ? { "retry-after": String(DEVICE_COUNT_QUOTA_RETRY_AFTER_SECONDS) }
      : undefined,
  );
}

function preconditionRequired(): Response {
  return jsonError("account_epoch_required", 428);
}

function preconditionFailed(): Response {
  return jsonError("account_epoch_mismatch", 412);
}

function unsupportedProtocolVersion(): Response {
  return jsonError("unsupported_protocol_version", 406);
}

function unsupportedCapabilities(): Response {
  return jsonError("unsupported_capabilities", 406);
}

function methodNotAllowed(methods: string[]): Response {
  return jsonError("method_not_allowed", 405, { allow: methods.join(", ") });
}

function notFound(): Response {
  return jsonError("not_found", 404);
}

/** Installed apps reject unknown fields. Operational counters stay internal. */
function appGatewayStatus(status: GatewayStatus): Pick<GatewayStatus,
  "gatewayId" | "state" | "connected" | "createdAt" | "channelCount" |
  "deviceCount" | "queuedMessageCount" | "undeliveredEventCount" | "undeliveredBytes"
> {
  return {
    gatewayId: status.gatewayId,
    state: status.state,
    connected: status.connected,
    createdAt: status.createdAt,
    channelCount: status.channelCount,
    deviceCount: status.deviceCount,
    queuedMessageCount: status.queuedMessageCount,
    undeliveredEventCount: status.undeliveredEventCount,
    undeliveredBytes: status.undeliveredBytes,
  };
}
