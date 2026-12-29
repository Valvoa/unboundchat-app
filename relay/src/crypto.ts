// SPDX-License-Identifier: MIT
const encoder = new TextEncoder();

export function randomSecret(byteLength = 32): string {
  const bytes = crypto.getRandomValues(new Uint8Array(byteLength));
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

export async function sha256(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", encoder.encode(value));
  return bytesToHex(new Uint8Array(digest));
}

export async function sha256Bytes(value: string): Promise<ArrayBuffer> {
  return crypto.subtle.digest("SHA-256", encoder.encode(value));
}

export function decodeBase64Url(value: string): string | null {
  if (!/^[A-Za-z0-9_-]+$/.test(value)) return null;
  try {
    const base64 = value.replaceAll("-", "+").replaceAll("_", "/");
    const padded = base64.padEnd(Math.ceil(base64.length / 4) * 4, "=");
    const binary = atob(padded);
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(
      Uint8Array.from(binary, (character) => character.charCodeAt(0)),
    );
  } catch (error) {
    void error;
    return null;
  }
}

export async function hmacHex(secret: string, message: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(message));
  return bytesToHex(new Uint8Array(signature));
}

const ENROLLMENT_TOKEN_PURPOSE = "unbound-relay-enrollment-token:v1";

export async function signEnrollmentToken(
  tokenDoId: string,
  secret: string,
  internalKey: string,
): Promise<string> {
  if (
    !/^[0-9a-f]{64}$/.test(tokenDoId) ||
    !/^[A-Za-z0-9_-]{43}$/.test(secret) ||
    internalKey.length < 32
  ) {
    throw new Error("invalid_enrollment_token_signing_input");
  }
  const mac = await hmacHex(
    internalKey,
    `${ENROLLMENT_TOKEN_PURPOSE}\0${tokenDoId}\0${secret}`,
  );
  return `${tokenDoId}.${secret}.${mac}`;
}

export async function verifyEnrollmentTokenEnvelope(
  value: string,
  internalKey: string,
): Promise<{ tokenDoId: string; secret: string } | null> {
  if (internalKey.length < 32) throw new Error("invalid_relay_internal_key");
  const parts = value.split(".");
  if (parts.length !== 3) return null;
  const [tokenDoId, secret, mac] = parts;
  if (
    tokenDoId === undefined ||
    secret === undefined ||
    mac === undefined ||
    !/^[0-9a-f]{64}$/.test(tokenDoId) ||
    !/^[A-Za-z0-9_-]{43}$/.test(secret) ||
    !/^[0-9a-f]{64}$/.test(mac)
  ) {
    return null;
  }
  const expected = await hmacHex(
    internalKey,
    `${ENROLLMENT_TOKEN_PURPOSE}\0${tokenDoId}\0${secret}`,
  );
  return constantTimeEqual(mac, expected) ? { tokenDoId, secret } : null;
}

export interface EnrollmentKeySelection {
  formatVersion: 1 | 2;
  signingKeyVersion: number;
  routingKeyVersion: number;
}

export interface EnrollmentKeyEnvironment {
  RELAY_INTERNAL_KEY: string;
  RELAY_ENROLLMENT_SIGNING_KEYS: string;
  RELAY_ENROLLMENT_SIGNING_KEY_VERSION: string;
  RELAY_GATEWAY_ID_KEYS: string;
  RELAY_GATEWAY_ID_KEY_VERSION: string;
}

export interface InternalProofKeyEnvironment {
  RELAY_INTERNAL_KEY: string;
  RELAY_INTERNAL_PROOF_KEYS: string;
  RELAY_INTERNAL_PROOF_KEY_VERSION: string;
  RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT?: string;
  RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION?: string;
  RELAY_INTERNAL_PROOF_CUTOVER_AT?: string;
}

export interface InternalProofInput {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
  deviceId: string;
  method: string;
  path: string;
  expiresAt: number;
}
export interface RichInternalProofInput extends InternalProofInput {
  protocolVersion?: 3;
  channelId?: string;
  conversationId?: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: readonly string[];
}

function positiveVersion(value: unknown): number {
  if (typeof value !== "string" || !/^[1-9]\d{0,8}$/.test(value)) {
    throw new Error("invalid_internal_key_version");
  }
  return Number(value);
}
function internalMaster(ring: unknown, version: number): ArrayBuffer {
  try {
    return operationalMaster(ring, version);
  } catch {
    throw new Error("invalid_internal_key_ring");
  }
}
function positiveVersionNumber(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) &&
    value > 0 && value <= 999999999;
}
export function validEnrollmentKeySelection(
  value: unknown,
): value is EnrollmentKeySelection {
  if (value === null || typeof value !== "object") return false;
  const format = Reflect.get(value, "formatVersion");
  const signing = Reflect.get(value, "signingKeyVersion");
  const routing = Reflect.get(value, "routingKeyVersion");
  return format === 1
    ? signing === 0 && routing === 0
    : format === 2 && positiveVersionNumber(signing) &&
      positiveVersionNumber(routing);
}
export function selectEnrollmentKeys(
  env: EnrollmentKeyEnvironment,
): EnrollmentKeySelection {
  const signingKeyVersion = positiveVersion(
    env.RELAY_ENROLLMENT_SIGNING_KEY_VERSION,
  );
  const routingKeyVersion = positiveVersion(env.RELAY_GATEWAY_ID_KEY_VERSION);
  internalMaster(env.RELAY_ENROLLMENT_SIGNING_KEYS, signingKeyVersion);
  internalMaster(env.RELAY_GATEWAY_ID_KEYS, routingKeyVersion);
  return { formatVersion: 2, signingKeyVersion, routingKeyVersion };
}
async function rawHmacHex(
  master: ArrayBuffer,
  message: string,
): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    master,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  return bytesToHex(
    new Uint8Array(
      await crypto.subtle.sign("HMAC", key, encoder.encode(message)),
    ),
  );
}
function enrollmentMessage(
  tokenDoId: string,
  secret: string,
  selected: EnrollmentKeySelection,
): string {
  return JSON.stringify([
    "unbound-relay-enrollment-token:v2",
    2,
    selected.signingKeyVersion,
    selected.routingKeyVersion,
    tokenDoId,
    secret,
  ]);
}
export async function signSelectedEnrollmentToken(
  tokenDoId: string,
  secret: string,
  selection: EnrollmentKeySelection,
  env: EnrollmentKeyEnvironment,
): Promise<string> {
  if (
    !validEnrollmentKeySelection(selection) ||
    !/^[0-9a-f]{64}$/.test(tokenDoId) || !/^[A-Za-z0-9_-]{43}$/.test(secret)
  ) throw new Error("invalid_enrollment_token_signing_input");
  const selected = { ...selection };
  if (selected.formatVersion === 1) {
    return signEnrollmentToken(tokenDoId, secret, env.RELAY_INTERNAL_KEY);
  }
  const mac = await rawHmacHex(
    internalMaster(
      env.RELAY_ENROLLMENT_SIGNING_KEYS,
      selected.signingKeyVersion,
    ),
    enrollmentMessage(tokenDoId, secret, selected),
  );
  return `${tokenDoId}.${secret}.v2.${selected.signingKeyVersion}.${selected.routingKeyVersion}.${mac}`;
}
export async function verifySelectedEnrollmentTokenEnvelope(
  value: string,
  env: EnrollmentKeyEnvironment,
): Promise<
  ({ tokenDoId: string; secret: string } & EnrollmentKeySelection) | null
> {
  const parts = value.split(".");
  if (parts.length === 3) {
    const legacy = await verifyEnrollmentTokenEnvelope(
      value,
      env.RELAY_INTERNAL_KEY,
    );
    return legacy === null ? null : {
      ...legacy,
      formatVersion: 1,
      signingKeyVersion: 0,
      routingKeyVersion: 0,
    };
  }
  if (parts.length !== 6) return null;
  const [tokenDoId, secret, format, signing, routing, mac] = parts;
  if (
    format !== "v2" || !/^[1-9]\d{0,8}$/.test(signing!) ||
    !/^[1-9]\d{0,8}$/.test(routing!) || !/^[0-9a-f]{64}$/.test(tokenDoId!) ||
    !/^[A-Za-z0-9_-]{43}$/.test(secret!) || !/^[0-9a-f]{64}$/.test(mac!)
  ) return null;
  const selected: EnrollmentKeySelection = {
    formatVersion: 2,
    signingKeyVersion: Number(signing),
    routingKeyVersion: Number(routing),
  };
  const expected = await rawHmacHex(
    internalMaster(
      env.RELAY_ENROLLMENT_SIGNING_KEYS,
      selected.signingKeyVersion,
    ),
    enrollmentMessage(tokenDoId!, secret!, selected),
  );
  return constantTimeEqual(mac!, expected)
    ? { tokenDoId: tokenDoId!, secret: secret!, ...selected }
    : null;
}
export async function deriveAssignedGatewayId(
  tokenDoId: string,
  selected: EnrollmentKeySelection,
  env: EnrollmentKeyEnvironment,
): Promise<string> {
  if (
    !/^[0-9a-f]{64}$/.test(tokenDoId) || !validEnrollmentKeySelection(selected)
  ) throw new Error("invalid_gateway_routing_input");
  if (selected.formatVersion === 1) {
    if (
      typeof env.RELAY_INTERNAL_KEY !== "string" ||
      env.RELAY_INTERNAL_KEY.length < 32
    ) throw new Error("invalid_relay_internal_key");
    return `gw-${await hmacHex(
      env.RELAY_INTERNAL_KEY,
      `unbound-relay-gateway-id:v1\0${tokenDoId}`,
    )}`;
  }
  return `gw-${await rawHmacHex(
    internalMaster(env.RELAY_GATEWAY_ID_KEYS, selected.routingKeyVersion),
    JSON.stringify([
      "unbound-relay-gateway-id:v2",
      2,
      selected.routingKeyVersion,
      tokenDoId,
    ]),
  )}`;
}
export function legacyInternalProofMessage(input: InternalProofInput): string {
  return JSON.stringify([
    "unbound-relay-internal-request:v1",
    input.accountId,
    input.accountGeneration,
    input.gatewayId,
    input.gatewayGeneration,
    input.deviceId,
    input.method,
    input.path,
    input.expiresAt,
  ]);
}
export function legacyRichInternalProofMessage(
  input: RichInternalProofInput,
): string {
  return JSON.stringify([
    "unbound-relay-internal-request:v2:rich",
    input.accountId,
    input.accountGeneration,
    input.gatewayId,
    input.gatewayGeneration,
    input.deviceId,
    input.deviceGeneration,
    input.capabilityRevision,
    input.acceptedCapabilities,
    input.method,
    input.path,
    input.expiresAt,
  ]);
}
export function conversationInternalProofMessage(input: RichInternalProofInput): string {
  return JSON.stringify(["unbound-relay-internal-request:v3:conversation",3,
    JSON.parse(legacyRichInternalProofMessage(input)),input.channelId ?? null,input.conversationId ?? null]);
}
function proofMessage(
  input: InternalProofInput | RichInternalProofInput,
  version: number,
  rich: boolean,
): string {
  return JSON.stringify([
    "unbound-relay-internal-proof:v2",
    2,
    version,
    rich ? "rich" : "base",
    JSON.parse(
      rich
        ? (input as RichInternalProofInput).protocolVersion === 3
          ? conversationInternalProofMessage(input as RichInternalProofInput)
          : legacyRichInternalProofMessage(input as RichInternalProofInput)
        : legacyInternalProofMessage(input),
    ),
  ]);
}
function proofInputValid(
  input: InternalProofInput | RichInternalProofInput,
  now: number,
  rich: boolean,
): boolean {
  if (
    !Number.isSafeInteger(now) || now < 0 ||
    !Number.isSafeInteger(input.expiresAt) || input.expiresAt < now ||
    input.expiresAt > now + 30
  ) return false;
  if (
    ![
      input.accountId,
      input.accountGeneration,
      input.gatewayId,
      input.gatewayGeneration,
      input.deviceId,
      input.method,
      input.path,
    ].every((value) =>
      typeof value === "string" && value.length > 0 && value.length <= 4096
    )
  ) return false;
  if (!rich) return true;
  const value = input as RichInternalProofInput;
  return typeof value.deviceGeneration === "string" &&
    value.deviceGeneration.length > 0 &&
    value.deviceGeneration.length <= 4096 &&
    Number.isSafeInteger(value.capabilityRevision) &&
    value.capabilityRevision >= 0 &&
    Array.isArray(value.acceptedCapabilities) &&
    value.acceptedCapabilities.length <= (value.protocolVersion === 3 ? 32 : 16) &&
    (value.protocolVersion === undefined || value.protocolVersion === 3 &&
      ((value.channelId === undefined && value.conversationId === undefined) ||
       typeof value.channelId === "string" && typeof value.conversationId === "string" &&
       /^[0-9a-f-]{36}$/i.test(value.channelId) && /^[0-9a-f-]{36}$/i.test(value.conversationId))) &&
    value.acceptedCapabilities.every((item) =>
      typeof item === "string" && item.length > 0 && item.length <= 128
    );
}
function proofConfiguration(env: InternalProofKeyEnvironment) {
  const current = positiveVersion(env.RELAY_INTERNAL_PROOF_KEY_VERSION);
  internalMaster(env.RELAY_INTERNAL_PROOF_KEYS, current);
  const fields = [
    env.RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT,
    env.RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION,
    env.RELAY_INTERNAL_PROOF_CUTOVER_AT,
  ];
  if (fields.every((value) => value === undefined || value === "")) {
    return { current, previous: null };
  }
  const [format, version, cutover] = fields;
  if (
    (format !== "1" && format !== "2") || typeof cutover !== "string" ||
    !/^[1-9]\d{0,15}$/.test(cutover) ||
    !Number.isSafeInteger(Number(cutover) + 30)
  ) throw new Error("invalid_internal_proof_overlap");
  const previousVersion = format === "1" && version === "0"
    ? 0
    : positiveVersion(version);
  if (
    (format === "1" && previousVersion !== 0) ||
    (format === "2" && previousVersion === current)
  ) throw new Error("invalid_internal_proof_overlap");
  if (format === "1") {
    if (
      typeof env.RELAY_INTERNAL_KEY !== "string" ||
      env.RELAY_INTERNAL_KEY.length < 32
    ) throw new Error("invalid_relay_internal_key");
  } else internalMaster(env.RELAY_INTERNAL_PROOF_KEYS, previousVersion);
  return {
    current,
    previous: {
      format: Number(format),
      version: previousVersion,
      deadline: Number(cutover) + 30,
    },
  };
}
async function signProof(
  input: InternalProofInput | RichInternalProofInput,
  env: InternalProofKeyEnvironment,
  now: number,
  rich: boolean,
): Promise<string> {
  const config = proofConfiguration(env);
  if (!proofInputValid(input, now, rich)) {
    throw new Error("invalid_internal_proof_input");
  }
  const mac = await rawHmacHex(
    internalMaster(env.RELAY_INTERNAL_PROOF_KEYS, config.current),
    proofMessage(input, config.current, rich),
  );
  return `p2.${config.current}.${mac}`;
}
function proofEligible(
  input: InternalProofInput | RichInternalProofInput,
  config: ReturnType<typeof proofConfiguration>,
  now: number,
  rich: boolean,
  format: 1 | 2,
  version: number,
): boolean {
  if (!proofInputValid(input, now, rich)) return false;
  if (rich && (input as RichInternalProofInput).protocolVersion === 3 && format !== 2) return false;
  if (format === 2 && version === config.current) return true;
  const previous = config.previous;
  return previous !== null && previous.format === format &&
    previous.version === version && now <= previous.deadline &&
    input.expiresAt <= previous.deadline;
}
async function verifyProof(
  input: InternalProofInput | RichInternalProofInput,
  proof: string,
  env: InternalProofKeyEnvironment,
  now: number | undefined,
  rich: boolean,
): Promise<boolean> {
  // An explicit timestamp is only for deterministic vectors. Production callers
  // omit it so expiry and cutover are sampled again after awaited crypto.
  const clock = () => now ?? Math.floor(Date.now() / 1000);
  const config = proofConfiguration(env);
  const match = /^p2\.([1-9]\d{0,8})\.([0-9a-f]{64})$/.exec(proof);
  const legacy = /^[0-9a-f]{64}$/.test(proof);
  if (match === null && !legacy) return false;
  const format = legacy ? 1 : 2, version = legacy ? 0 : Number(match![1]);
  if (!proofEligible(input, config, clock(), rich, format, version)) return false;
  const message = () => legacy
    ? rich ? legacyRichInternalProofMessage(input as RichInternalProofInput)
      : legacyInternalProofMessage(input)
    : proofMessage(input, version, rich);
  const authenticatedMessage = message();
  const legacyKey = env.RELAY_INTERNAL_KEY;
  const selectedKey = legacy ? null : internalMaster(env.RELAY_INTERNAL_PROOF_KEYS, version);
  const expected = legacy
    ? await hmacHex(legacyKey, authenticatedMessage)
    : await rawHmacHex(selectedKey!, authenticatedMessage);
  if (!constantTimeEqual(legacy ? proof : match![2]!, expected)) return false;
  // Configuration can cut over while HMAC is held. Eligibility and the exact
  // authenticated key/fields must still hold before the caller publishes work.
  if (!proofEligible(input, proofConfiguration(env), clock(), rich, format, version) ||
      message() !== authenticatedMessage) return false;
  return legacy ? constantTimeEqual(legacyKey, env.RELAY_INTERNAL_KEY)
    : constantTimeEqual(
      bytesToHex(new Uint8Array(selectedKey!)),
      bytesToHex(new Uint8Array(internalMaster(env.RELAY_INTERNAL_PROOF_KEYS, version))),
    );
}
export function signInternalProof(
  input: InternalProofInput,
  env: InternalProofKeyEnvironment,
  nowSeconds = Math.floor(Date.now() / 1000),
): Promise<string> {
  return signProof(input, env, nowSeconds, false);
}
export function signRichInternalProof(
  input: RichInternalProofInput,
  env: InternalProofKeyEnvironment,
  nowSeconds = Math.floor(Date.now() / 1000),
): Promise<string> {
  return signProof(input, env, nowSeconds, true);
}
export function verifyInternalProof(
  input: InternalProofInput,
  proof: string,
  env: InternalProofKeyEnvironment,
  nowSeconds?: number,
): Promise<boolean> {
  return verifyProof(input, proof, env, nowSeconds, false);
}
export function verifyRichInternalProof(
  input: RichInternalProofInput,
  proof: string,
  env: InternalProofKeyEnvironment,
  nowSeconds?: number,
): Promise<boolean> {
  return verifyProof(input, proof, env, nowSeconds, true);
}

export function constantTimeEqual(left: string, right: string): boolean {
  const leftBytes = encoder.encode(left);
  const rightBytes = encoder.encode(right);
  if (leftBytes.byteLength !== rightBytes.byteLength) return false;
  return crypto.subtle.timingSafeEqual(leftBytes, rightBytes);
}

export async function constantTimeSecretEqual(
  left: string,
  right: string,
): Promise<boolean> {
  const [leftDigest, rightDigest] = await Promise.all([
    sha256Bytes(left),
    sha256Bytes(right),
  ]);
  return crypto.subtle.timingSafeEqual(leftDigest, rightDigest);
}

export interface EncryptedContent {
  aadVersion: number;
  keyVersion: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
  byteLength: number;
}

export interface ContentIdentity {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
  kind: "message" | "inbound" | "event" | "channel" | "prompt" | "media_metadata";
  recordId: string;
  direction: "app_to_hermes" | "hermes_to_app" | "gateway_metadata";
  channelId: string;
  messageId: string;
  eventType: string;
  createdAt: number;
  expiresAt: number;
  revision: number;
}

export interface DataKeyEnvironment {
  RELAY_DATA_KEYS: string;
  RELAY_DATA_KEY_VERSION: string;
}

export type ContentStorageFormat = "rich_payload_v1" | "media_payload_v1";

export type DecryptedContent =
  | { storageFormat: "legacy_text"; plaintext: string }
  | { storageFormat: "rich_payload_v1"; plaintext: string }
  | { storageFormat: "media_payload_v1"; plaintext: string };

export async function encryptContent(
  plaintext: string,
  identity: ContentIdentity,
  env: DataKeyEnvironment,
  storageFormat: ContentStorageFormat,
): Promise<EncryptedContent> {
  const aadVersion = storageFormat === "media_payload_v1" ? 4 : 3;
  const keyVersion = parseKeyVersion(env.RELAY_DATA_KEY_VERSION);
  const key = await deriveContentKey(
    env.RELAY_DATA_KEYS,
    keyVersion,
    aadVersion,
    identity,
  );
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt(
    {
      name: "AES-GCM",
      iv: nonce,
      additionalData: additionalData(
        aadVersion,
        keyVersion,
        identity,
        storageFormat,
      ),
      tagLength: 128,
    },
    key,
    encoder.encode(plaintext),
  );
  return {
    aadVersion,
    keyVersion,
    nonce: nonce.buffer,
    ciphertext,
    byteLength: nonce.byteLength + ciphertext.byteLength,
  };
}

export async function decryptContent(
  encrypted: Pick<
    EncryptedContent,
    "keyVersion" | "nonce" | "ciphertext"
  > & { aadVersion?: number },
  identity: ContentIdentity,
  env: DataKeyEnvironment,
): Promise<DecryptedContent> {
  if (encrypted.nonce.byteLength !== 12 || encrypted.ciphertext.byteLength < 16) {
    throw new Error("content_decryption_failed");
  }
  const aadVersion = encrypted.aadVersion ?? 1;
  if (aadVersion !== 1 && aadVersion !== 2 && aadVersion !== 3 &&
      aadVersion !== 4) {
    throw new Error("content_decryption_failed");
  }
  const key = await deriveContentKey(
    env.RELAY_DATA_KEYS,
    encrypted.keyVersion,
    aadVersion,
    identity,
  );
  try {
    const plaintext = await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: encrypted.nonce,
        additionalData: additionalData(
          aadVersion,
          encrypted.keyVersion,
          identity,
          aadVersion === 3
            ? "rich_payload_v1"
            : aadVersion === 4 ? "media_payload_v1" : undefined,
        ),
        tagLength: 128,
      },
      key,
      encrypted.ciphertext,
    );
    const decoded = new TextDecoder("utf-8", {
      fatal: true,
      ignoreBOM: false,
    }).decode(plaintext);
    return aadVersion === 3
      ? { storageFormat: "rich_payload_v1", plaintext: decoded }
      : aadVersion === 4
        ? { storageFormat: "media_payload_v1", plaintext: decoded }
        : { storageFormat: "legacy_text", plaintext: decoded };
  } catch (error) {
    void error;
    throw new Error("content_decryption_failed");
  }
}

function parseKeyVersion(value: string): number {
  if (!/^(?:0|[1-9]\d{0,8})$/.test(value)) {
    throw new Error("invalid_data_key_version");
  }
  return Number(value);
}

async function deriveContentKey(
  serializedKeys: string,
  keyVersion: number,
  aadVersion: number,
  identity: ContentIdentity,
): Promise<CryptoKey> {
  if (serializedKeys.length < 1 || serializedKeys.length > 16 * 1024) {
    throw new Error("invalid_data_keys");
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(serializedKeys);
  } catch (error) {
    void error;
    throw new Error("invalid_data_keys");
  }
  if (
    parsed === null ||
    typeof parsed !== "object" ||
    Array.isArray(parsed) ||
    Object.keys(parsed).length > 16
  ) {
    throw new Error("invalid_data_keys");
  }
  let master: ArrayBuffer | null = null;
  for (const [version, encoded] of Object.entries(parsed)) {
    if (!/^(?:0|[1-9]\d{0,8})$/.test(version) || typeof encoded !== "string") {
      throw new Error("invalid_data_keys");
    }
    const decoded = decodeBase64UrlBytes(encoded);
    if (decoded === null || decoded.byteLength !== 32) {
      throw new Error("invalid_data_key");
    }
    if (version === String(keyVersion)) master = decoded;
  }
  if (master === null) throw new Error("missing_data_key_version");
  const imported = await crypto.subtle.importKey("raw", master, "HKDF", false, [
    "deriveKey",
  ]);
  const salt = aadVersion === 1
    ? await sha256Bytes(
        `unbound-relay\0${identity.accountId}\0${identity.gatewayId}`,
      )
    : await sha256Bytes(
        JSON.stringify([
          aadVersion === 2
            ? "unbound-relay-content-key:v2"
            : aadVersion === 3
              ? "unbound-relay-content-key:v3"
              : "unbound-relay-content-key:v4",
          keyVersion,
          identity.accountId,
          identity.accountGeneration,
          identity.gatewayId,
          identity.gatewayGeneration,
        ]),
      );
  return crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt,
      info: encoder.encode(
        aadVersion === 1
          ? "unbound-relay-content-v1"
          : aadVersion === 2
            ? `unbound-relay-content:v2:${identity.kind}`
            : aadVersion === 3
              ? `unbound-relay-content:v3:rich_payload_v1:${identity.kind}`
              : `unbound-relay-content:v4:media_payload_v1:${identity.kind}`,
      ),
    },
    imported,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

function decodeBase64UrlBytes(value: string): ArrayBuffer | null {
  if (!/^[A-Za-z0-9_-]+$/.test(value)) return null;
  try {
    const base64 = value.replaceAll("-", "+").replaceAll("_", "/");
    const binary = atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, "="));
    return Uint8Array.from(binary, (character) => character.charCodeAt(0)).buffer;
  } catch (error) {
    void error;
    return null;
  }
}

function additionalData(
  aadVersion: number,
  keyVersion: number,
  identity: ContentIdentity,
  storageFormat?: ContentStorageFormat,
): Uint8Array {
  if (aadVersion === 1) {
    return encoder.encode(
      JSON.stringify([
        "unbound-relay-content-v1",
        identity.accountId,
        identity.gatewayId,
        identity.kind,
        identity.recordId,
        identity.expiresAt,
      ]),
    );
  }
  return encoder.encode(
    JSON.stringify([
      aadVersion === 2
        ? "unbound-relay-content-aad:v2"
        : aadVersion === 3
          ? "unbound-relay-content-aad:v3"
          : "unbound-relay-content-aad:v4",
      ...(aadVersion === 3 || aadVersion === 4 ? [storageFormat] : []),
      keyVersion,
      identity.accountId,
      identity.accountGeneration,
      identity.gatewayId,
      identity.gatewayGeneration,
      identity.kind,
      identity.recordId,
      identity.direction,
      identity.channelId,
      identity.messageId,
      identity.eventType,
      identity.createdAt,
      identity.expiresAt,
      identity.revision,
    ]),
  );
}

export interface OperationalIdentity {
  purpose:
    | "enrollment_token"
    | "prepared_gateway"
    | "active_gateway"
    | "device_push"
    | "apns_provider_token";
  accountId: string;
  accountGeneration: string;
  objectId: string;
  generation: string;
  revision: number;
}

export interface OperationalKeyEnvironment {
  RELAY_INTERNAL_KEY?: string;
  RELAY_OPERATIONAL_KEYS?: string;
  RELAY_OPERATIONAL_KEY_VERSION?: string;
}

export interface SealedOperationalValue {
  formatVersion: 1 | 2;
  keyVersion: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
}

export interface OperationalKeyUsage {
  family: "operational";
  purpose: OperationalIdentity["purpose"];
  formatVersion: 1 | 2;
  keyVersion: number;
  recordCount: number;
  byteCount: number;
}

export function validOperationalKeyTag(
  formatVersion: unknown,
  keyVersion: unknown,
): boolean {
  return (formatVersion === 1 && keyVersion === 0) ||
    (formatVersion === 2 && typeof keyVersion === "number" &&
      Number.isSafeInteger(keyVersion) && keyVersion > 0 &&
      keyVersion <= 999_999_999);
}

/** New writes require the independent operational ring. Legacy is read-only. */
export async function sealOperationalJson(
  value: unknown,
  identity: OperationalIdentity,
  env: OperationalKeyEnvironment,
): Promise<SealedOperationalValue> {
  const keyVersion = operationalWriteVersion(env.RELAY_OPERATIONAL_KEY_VERSION);
  const key = await deriveVersionedOperationalKey(
    identity,
    keyVersion,
    env.RELAY_OPERATIONAL_KEYS,
  );
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt(
    {
      name: "AES-GCM",
      iv: nonce,
      additionalData: versionedOperationalAad(identity, keyVersion),
      tagLength: 128,
    },
    key,
    encoder.encode(JSON.stringify(value)),
  );
  return { formatVersion: 2, keyVersion, nonce: nonce.buffer, ciphertext };
}

export async function openOperationalJson<T>(
  sealed: SealedOperationalValue,
  identity: OperationalIdentity,
  env: OperationalKeyEnvironment,
): Promise<T> {
  if (
    !validOperationalKeyTag(sealed.formatVersion, sealed.keyVersion) ||
    !(sealed.nonce instanceof ArrayBuffer) ||
    !(sealed.ciphertext instanceof ArrayBuffer) ||
    sealed.nonce.byteLength !== 12 || sealed.ciphertext.byteLength < 16
  ) {
    throw new Error("operational_decryption_failed");
  }
  // Only an explicit legacy tag selects the original key, HKDF and AAD.
  const legacyKey = env.RELAY_INTERNAL_KEY;
  if (sealed.formatVersion === 1 && typeof legacyKey !== "string") {
    throw new Error("invalid_relay_internal_key");
  }
  const key = sealed.formatVersion === 1
    ? await deriveOperationalKey(identity, legacyKey!)
    : await deriveVersionedOperationalKey(
      identity,
      sealed.keyVersion,
      env.RELAY_OPERATIONAL_KEYS,
    );
  try {
    const plaintext = await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: sealed.nonce,
        additionalData: sealed.formatVersion === 1
          ? operationalAad(identity)
          : versionedOperationalAad(identity, sealed.keyVersion),
        tagLength: 128,
      },
      key,
      sealed.ciphertext,
    );
    return JSON.parse(
      new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(
        plaintext,
      ),
    ) as T;
  } catch (error) {
    void error;
    throw new Error("operational_decryption_failed");
  }
}

/** The ring version every new operational seal is written at. Key retirement
 * compares stored tags against exactly this, so it cannot invent a target the
 * writer would not use. */
export function operationalWriteKeyVersion(
  env: OperationalKeyEnvironment,
): number {
  return operationalWriteVersion(env.RELAY_OPERATIONAL_KEY_VERSION);
}

function operationalWriteVersion(value: unknown): number {
  if (typeof value !== "string" || !/^[1-9]\d{0,8}$/.test(value)) {
    throw new Error("invalid_operational_key_version");
  }
  return Number(value);
}

function operationalMaster(
  serialized: unknown,
  keyVersion: number,
): ArrayBuffer {
  if (
    typeof serialized !== "string" || serialized.length < 1 ||
    serialized.length > 16_384
  ) {
    throw new Error("invalid_operational_keys");
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(serialized);
  } catch {
    throw new Error("invalid_operational_keys");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("invalid_operational_keys");
  }
  const entries = Object.entries(parsed);
  // JSON.parse alone accepts duplicate and escaped property names. The ring
  // grammar contains only canonical version/key strings; reject ambiguity.
  const tokens = serialized.match(/"(?:[^"\\]|\\.)*"/g) ?? [];
  if (
    entries.length < 1 || entries.length > 16 ||
    tokens.length !== entries.length * 2 ||
    tokens.some((token, index) =>
      index % 2 === 0
        ? !/^"[1-9]\d{0,8}"$/.test(token)
        : !/^"[A-Za-z0-9_-]{43}"$/.test(token)
    )
  ) {
    throw new Error("invalid_operational_keys");
  }
  let selected: ArrayBuffer | null = null;
  for (const [version, encoded] of entries) {
    if (!/^[1-9]\d{0,8}$/.test(version) || typeof encoded !== "string") {
      throw new Error("invalid_operational_keys");
    }
    const decoded = decodeBase64UrlBytes(encoded);
    if (
      decoded === null || decoded.byteLength !== 32 ||
      encodeOperationalKey(decoded) !== encoded
    ) {
      throw new Error("invalid_operational_keys");
    }
    if (version === String(keyVersion)) selected = decoded;
  }
  if (selected === null) throw new Error("missing_operational_key_version");
  return selected;
}

function encodeOperationalKey(bytes: ArrayBuffer): string {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

function operationalContext(
  identity: OperationalIdentity,
  keyVersion: number,
): unknown[] {
  if (
    !["enrollment_token", "prepared_gateway", "active_gateway", "device_push"]
      .includes(identity.purpose) ||
    [
      identity.accountId,
      identity.accountGeneration,
      identity.objectId,
      identity.generation,
    ]
      .some((value) =>
        typeof value !== "string" || value.length < 1 || value.length > 200
      ) ||
    !Number.isSafeInteger(identity.revision) || identity.revision < 1
  ) {
    throw new Error("invalid_operational_identity");
  }
  return [
    2,
    keyVersion,
    identity.purpose,
    identity.accountId,
    identity.accountGeneration,
    identity.objectId,
    identity.generation,
    identity.revision,
  ];
}

async function deriveVersionedOperationalKey(
  identity: OperationalIdentity,
  keyVersion: number,
  serialized: unknown,
): Promise<CryptoKey> {
  const context = operationalContext(identity, keyVersion);
  const master = operationalMaster(serialized, keyVersion);
  const imported = await crypto.subtle.importKey("raw", master, "HKDF", false, [
    "deriveKey",
  ]);
  return crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt: await sha256Bytes(
        JSON.stringify(["unbound-relay-operational-key:v2", ...context]),
      ),
      info: encoder.encode(`unbound-relay-operational:${identity.purpose}:v2`),
    },
    imported,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

function versionedOperationalAad(
  identity: OperationalIdentity,
  keyVersion: number,
): Uint8Array {
  return encoder.encode(JSON.stringify([
    "unbound-relay-operational-aad:v2",
    ...operationalContext(identity, keyVersion),
  ]));
}

async function deriveOperationalKey(
  identity: OperationalIdentity,
  internalKey: string,
): Promise<CryptoKey> {
  if (internalKey.length < 32) throw new Error("invalid_relay_internal_key");
  const imported = await crypto.subtle.importKey(
    "raw",
    encoder.encode(internalKey),
    "HKDF",
    false,
    ["deriveKey"],
  );
  return crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt: await sha256Bytes(
        JSON.stringify([
          "unbound-relay-operational-key:v1",
          identity.purpose,
          identity.accountId,
          identity.accountGeneration,
          identity.objectId,
          identity.generation,
        ]),
      ),
      info: encoder.encode(`unbound-relay-operational:${identity.purpose}:v1`),
    },
    imported,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

function operationalAad(identity: OperationalIdentity): Uint8Array {
  return encoder.encode(
    JSON.stringify([
      "unbound-relay-operational-aad:v1",
      identity.purpose,
      identity.accountId,
      identity.accountGeneration,
      identity.objectId,
      identity.generation,
      identity.revision,
    ]),
  );
}

export type FingerprintPurpose =
  | "message_content"
  | "outbound_action"
  | "reply_submission"
  | "prompt_action"
  | "prompt_answer"
  | "stop_action"
  | "media_upload"
  | "media_send"
  | "media_ack_intent"
  | "media_ack_event_evidence";

export interface FingerprintIdentity {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
}
export interface FingerprintKeyEnvironment {
  RELAY_INTERNAL_KEY?: string;
  RELAY_FINGERPRINT_KEYS?: string;
  RELAY_FINGERPRINT_KEY_VERSION?: string;
}
export type TaggedFingerprint = Readonly<
  { keyVersion: number; digest: string }
>;

export function validFingerprintVersion(value: unknown): value is number {
  return value === 0 || positiveVersionNumber(value);
}
export function selectFingerprintVersion(
  env: FingerprintKeyEnvironment,
): number {
  try {
    const version = positiveVersion(env.RELAY_FINGERPRINT_KEY_VERSION);
    operationalMaster(env.RELAY_FINGERPRINT_KEYS, version);
    return version;
  } catch {
    throw new Error("invalid_fingerprint_key_configuration");
  }
}
export async function fingerprintAtVersion(
  identity: FingerprintIdentity,
  purpose: FingerprintPurpose,
  value: string,
  keyVersion: number,
  env: FingerprintKeyEnvironment,
): Promise<TaggedFingerprint> {
  if (
    !validFingerprintVersion(keyVersion) || typeof value !== "string" ||
    ![
      "message_content",
      "outbound_action",
      "reply_submission",
      "prompt_action",
      "prompt_answer",
      "stop_action",
      "media_upload",
      "media_send",
      "media_ack_intent",
      "media_ack_event_evidence",
    ].includes(purpose) ||
    [
      identity.accountId,
      identity.accountGeneration,
      identity.gatewayId,
      identity.gatewayGeneration,
    ].some((item) => typeof item !== "string" || item.length === 0)
  ) {
    throw new Error("invalid_fingerprint_input");
  }
  const fields = [
    purpose,
    identity.accountId,
    identity.accountGeneration,
    identity.gatewayId,
    identity.gatewayGeneration,
    value,
  ];
  // Snapshot both the authenticated input and selected key before crypto yields.
  let key: ArrayBuffer;
  let message: string;
  try {
    if (keyVersion === 0) {
      if (
        typeof env.RELAY_INTERNAL_KEY !== "string" ||
        env.RELAY_INTERNAL_KEY.length < 32
      ) throw new Error("missing_legacy_key");
      key = encoder.encode(env.RELAY_INTERNAL_KEY).buffer;
      message = JSON.stringify(["unbound-relay-fingerprint:v1", ...fields]);
    } else {
      key = operationalMaster(env.RELAY_FINGERPRINT_KEYS, keyVersion);
      message = JSON.stringify([
        "unbound-relay-fingerprint:v2",
        2,
        keyVersion,
        ...fields,
      ]);
    }
  } catch {
    throw new Error("invalid_fingerprint_key_configuration");
  }
  return Object.freeze({ keyVersion, digest: await rawHmacHex(key, message) });
}

export interface AbuseKeyEnvironment {
  RELAY_ABUSE_KEY?: string;
  RELAY_ABUSE_PREVIOUS_KEY?: string;
  RELAY_ABUSE_CUTOVER_AT?: string;
}
export interface AbuseBucketSelection {
  readonly phase: "steady" | "before" | "overlap" | "after";
}
interface AbuseKeySnapshot {
  readonly current: string;
  readonly previous: string | undefined;
  readonly cutover: string | undefined;
  readonly phase: AbuseBucketSelection["phase"];
  readonly keys: readonly string[];
}
// Selections are local capabilities, never serialized or published with secrets.
const abuseKeySnapshots = new WeakMap<AbuseBucketSelection, AbuseKeySnapshot>();
function abuseKeySnapshot(
  env: AbuseKeyEnvironment,
  nowSeconds: number,
): AbuseKeySnapshot {
  const current = env.RELAY_ABUSE_KEY;
  const previous = env.RELAY_ABUSE_PREVIOUS_KEY;
  const cutover = env.RELAY_ABUSE_CUTOVER_AT;
  if (
    !Number.isSafeInteger(nowSeconds) || nowSeconds < 0 ||
    typeof current !== "string" || current.length < 32
  ) throw new Error("invalid_relay_abuse_key");
  let phase: AbuseBucketSelection["phase"];
  let keys: readonly string[];
  if (
    (previous === undefined || previous === "") &&
    (cutover === undefined || cutover === "")
  ) {
    phase = "steady";
    keys = [current];
  } else {
    if (
      typeof previous !== "string" || previous.length < 32 ||
      previous === current ||
      typeof cutover !== "string" || !/^[1-9]\d{0,15}$/.test(cutover) ||
      !Number.isSafeInteger(Number(cutover) + 3600)
    ) throw new Error("invalid_relay_abuse_overlap");
    const startsAt = Number(cutover);
    phase = nowSeconds < startsAt
      ? "before"
      : nowSeconds < startsAt + 3600
      ? "overlap"
      : "after";
    keys = phase === "before"
      ? [previous]
      : phase === "overlap"
      ? [previous, current]
      : [current];
  }
  return Object.freeze({
    current,
    previous,
    cutover,
    phase,
    keys: Object.freeze(keys),
  });
}
export function selectAbuseBucketKeys(
  env: AbuseKeyEnvironment,
  nowSeconds = Math.floor(Date.now() / 1000),
): AbuseBucketSelection {
  const snapshot = abuseKeySnapshot(env, nowSeconds);
  const selection = Object.freeze({ phase: snapshot.phase });
  abuseKeySnapshots.set(selection, snapshot);
  return selection;
}
export function abuseBucketSelectionIsCurrent(
  selection: AbuseBucketSelection,
  env: AbuseKeyEnvironment,
  nowSeconds = Math.floor(Date.now() / 1000),
): boolean {
  const before = abuseKeySnapshots.get(selection);
  if (before === undefined) return false;
  try {
    const after = abuseKeySnapshot(env, nowSeconds);
    return before.current === after.current &&
      before.previous === after.previous &&
      before.cutover === after.cutover && before.phase === after.phase;
  } catch {
    return false;
  } // Invalid replacement configuration cannot authorize admission.
}
export async function deriveAbuseBucketNames(
  selection: AbuseBucketSelection,
  family: AbuseRouteFamily,
  ip: string | null,
): Promise<readonly string[]> {
  const snapshot = abuseKeySnapshots.get(selection);
  if (snapshot === undefined) throw new Error("invalid_relay_abuse_selection");
  const results = await Promise.allSettled(
    snapshot.keys.map((key) => abuseBucketName(key, family, ip)),
  );
  if (results.some((result) => result.status === "rejected")) {
    throw new Error("relay_abuse_derivation_failed");
  }
  const names = results.map((result) => (result as PromiseFulfilledResult<string>).value);
  if (new Set(names).size !== names.length) throw new Error("invalid_relay_abuse_selection");
  return Object.freeze(names);
}

export type AbuseRouteFamily =
  | "app_auth"
  | "account_delete_recovery"
  | "device_code"
  | "enroll"
  | "gateway_auth"
  | "operator_read"
  | "operator_retire"
  | "service_delete_failure";

export async function abuseBucketName(
  abuseKey: string,
  family: AbuseRouteFamily,
  ip: string | null,
): Promise<string> {
  if (abuseKey.length < 32) throw new Error("invalid_relay_abuse_key");
  const client = ip === null ? "anonymous" : ipv6AbusePrefix(ip);
  return hmacHex(
    abuseKey,
    `unbound-relay-abuse-bucket:v1\0${family}\0${client}`,
  );
}

function ipv6AbusePrefix(ip: string): string {
  if (!ip.includes(":")) return ip;
  // Only canonicalise real IPv6 addresses; unknown header values keep their
  // old bucket instead of accidentally joining an unrelated client's bucket.
  let canonical: string;
  try { canonical = new URL(`http://[${ip}]`).hostname.slice(1, -1); }
  catch { return ip; }
  const halves = canonical.split("::");
  if (halves.length > 2) return ip;
  const left = halves[0] ? halves[0].split(":") : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  const missing = 8 - left.length - right.length;
  if ((halves.length === 2 && missing < 1) ||
      (halves.length === 1 && missing !== 0)) return ip;
  const words = [...left, ...Array<string>(missing).fill("0"), ...right];
  if (words.length !== 8 || words.some((word) => !/^[0-9a-fA-F]{1,4}$/.test(word))) return ip;
  return words.slice(0, 4).map((word) => parseInt(word, 16).toString(16)).join(":") + "::/64";
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

/** Provider credentials have their own scope, never a manufactured user identity. */
export interface ApnsProviderIdentity {
  ownerId: string;
  configurationHash: string;
  revision: number;
}
export interface ApnsProviderProofInput {
  ownerId: string;
  configurationHash: string;
  operation: "issue" | "inspect" | "retire";
  nonce: string;
  expiresAt: number;
}
function providerContext(identity: ApnsProviderIdentity, keyVersion: number): unknown[] {
  if (!/^[0-9a-f]{64}$/.test(identity.ownerId) ||
      !/^[0-9a-f]{64}$/.test(identity.configurationHash) ||
      !Number.isSafeInteger(identity.revision) || identity.revision < 1) {
    throw new Error("invalid_apns_provider_identity");
  }
  return [2, keyVersion, "apns_provider_token", identity.ownerId,
    identity.configurationHash, identity.revision];
}
async function providerOperationalKey(identity: ApnsProviderIdentity,
  keyVersion: number, env: OperationalKeyEnvironment): Promise<CryptoKey> {
  const context = providerContext(identity, keyVersion);
  const master = await crypto.subtle.importKey("raw",
    operationalMaster(env.RELAY_OPERATIONAL_KEYS, keyVersion), "HKDF", false, ["deriveKey"]);
  return crypto.subtle.deriveKey({ name: "HKDF", hash: "SHA-256",
    salt: await sha256Bytes(JSON.stringify(["unbound-relay-operational-key:v2", ...context])),
    info: encoder.encode("unbound-relay-operational:apns_provider_token:v2") },
    master, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
}
export async function sealApnsProviderJson(value: unknown, identity: ApnsProviderIdentity,
  env: OperationalKeyEnvironment): Promise<SealedOperationalValue> {
  const keyVersion = operationalWriteKeyVersion(env);
  const key = await providerOperationalKey(identity, keyVersion, env);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce,
    additionalData: encoder.encode(JSON.stringify(["unbound-relay-operational-aad:v2",
      ...providerContext(identity, keyVersion)])), tagLength: 128 }, key,
    encoder.encode(JSON.stringify(value)));
  return { formatVersion: 2, keyVersion, nonce: nonce.buffer, ciphertext };
}
export async function openApnsProviderJson<T>(sealed: SealedOperationalValue,
  identity: ApnsProviderIdentity, env: OperationalKeyEnvironment): Promise<T> {
  if (sealed.formatVersion !== 2 || !validOperationalKeyTag(2, sealed.keyVersion) ||
      !(sealed.nonce instanceof ArrayBuffer) || sealed.nonce.byteLength !== 12 ||
      !(sealed.ciphertext instanceof ArrayBuffer) || sealed.ciphertext.byteLength < 16 ||
      sealed.ciphertext.byteLength > 4096) throw new Error("apns_provider_decryption_failed");
  const key = await providerOperationalKey(identity, sealed.keyVersion, env);
  try {
    const plaintext = await crypto.subtle.decrypt({ name: "AES-GCM", iv: sealed.nonce,
      additionalData: encoder.encode(JSON.stringify(["unbound-relay-operational-aad:v2",
        ...providerContext(identity, sealed.keyVersion)])), tagLength: 128 }, key, sealed.ciphertext);
    return JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(plaintext)) as T;
  } catch { throw new Error("apns_provider_decryption_failed"); }
}
function providerProofMessage(input: ApnsProviderProofInput, version: number): string {
  if (!/^[0-9a-f]{64}$/.test(input.ownerId) ||
      !/^[0-9a-f]{64}$/.test(input.configurationHash) ||
      !["issue", "inspect", "retire"].includes(input.operation) ||
      !/^[A-Za-z0-9_-]{43}$/.test(input.nonce) ||
      !Number.isSafeInteger(input.expiresAt) || input.expiresAt < 1) {
    throw new Error("invalid_apns_provider_proof");
  }
  return JSON.stringify(["unbound-relay-apns-provider-proof:v1", version,
    input.ownerId, input.configurationHash, input.operation, input.nonce, input.expiresAt]);
}
export async function signApnsProviderProof(input: ApnsProviderProofInput,
  env: InternalProofKeyEnvironment): Promise<string> {
  const version = positiveVersion(env.RELAY_INTERNAL_PROOF_KEY_VERSION);
  const mac = await rawHmacHex(internalMaster(env.RELAY_INTERNAL_PROOF_KEYS, version),
    providerProofMessage(input, version));
  return `v1.${version}.${mac}`;
}
export async function verifyApnsProviderProof(input: ApnsProviderProofInput, proof: string,
  env: InternalProofKeyEnvironment, now = Date.now()): Promise<boolean> {
  if (input.expiresAt <= now || input.expiresAt > now + 10_000) return false;
  const expected = await signApnsProviderProof(input, env);
  return constantTimeEqual(proof, expected);
}

/** Creation windows last a full day. Keep both rotation authorities for that
 * duration, even though the pre-auth traffic overlap is only one hour. */
export async function deriveGuestNetworkNames(selection: AbuseBucketSelection, ip: string | null): Promise<import("./mailbox/boot-creation-budget").NetworkWindow[]> {
  const snapshot = abuseKeySnapshots.get(selection);
  if (!snapshot) throw new Error("invalid_relay_abuse_selection");
  const keys = snapshot.previous && snapshot.cutover && Date.now() < (Number(snapshot.cutover) + 86400) * 1000
    ? snapshot.phase === "before" ? [snapshot.previous] : [snapshot.previous, snapshot.current]
    : [snapshot.current];
  let exact = ip ?? "anonymous";
  if (ip?.includes(":")) {
    try { exact = new URL(`http://[${ip}]`).hostname.slice(1, -1); }
    catch (error) { throw new Error("invalid_guest_network"); }
  }
  const prefix = ip === null ? "anonymous" : ipv6AbusePrefix(ip);
  const result: import("./mailbox/boot-creation-budget").NetworkWindow[] = [];
  for (const key of keys) {
    result.push({ name: `guest-network:${await hmacHex(key, `unbound-relay-guest-network:v1\0exact\0${exact}`)}`, prefix: false });
    if (prefix.endsWith("/64")) result.push({ name: `guest-prefix:${await hmacHex(key, `unbound-relay-guest-network:v1\0prefix64\0${prefix}`)}`, prefix: true });
  }
  return result;
}
