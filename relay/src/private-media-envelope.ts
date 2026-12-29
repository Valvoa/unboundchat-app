// SPDX-License-Identifier: MIT
/// <reference types="node" />
import { createHash } from "node:crypto";
import {
  MAX_MEDIA_PLAINTEXT_BYTES,
  MEDIA_PLAINTEXT_CHUNK_BYTES,
  MIN_MEDIA_PLAINTEXT_BYTES,
} from "./limits";
import type { DataKeyEnvironment } from "./crypto";

const encoder = new TextEncoder();
const envelopeMagic = encoder.encode("UHMR");
const envelopeHeaderBytes = 64;
const recordPrefixBytes = 16;
const finalDigestBytes = 32;

type MediaDirection = "app_to_hermes" | "hermes_to_app";

export interface MediaEnvelopeIdentity {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
  mediaId: string;
  direction: MediaDirection;
  physicalAttemptId: string;
}

interface MediaEnvelopeHeader {
  plaintextSize: number;
  chunkCount: number;
  keyVersion: number;
  physicalAttemptId: string;
  noncePrefix: Uint8Array;
}

export interface MediaEnvelopeUpload {
  body: ReadableStream<Uint8Array>;
  encodedSize: number;
  completion: Promise<{ plaintextSize: number; sha256: string }>;
  cancel: (reason?: unknown) => Promise<void>;
}

export interface MediaEnvelopeDownload {
  body: ReadableStream<Uint8Array>;
  completion: Promise<{ plaintextSize: number; sha256: string }>;
  cancel: (reason?: unknown) => Promise<void>;
}

interface MediaEnvelopeDownloadOptions {
  signal?: AbortSignal;
  beforePlaintext?: () => void;
}

interface MediaPump<T> {
  completion: Promise<T>;
  cancel: (reason?: unknown) => Promise<void>;
}

export function mediaEnvelopeEncodedSize(plaintextSize: number): number {
  validatePlaintextSize(plaintextSize);
  return plaintextSize + 32 * mediaEnvelopeChunkCount(plaintextSize) + 128;
}

function mediaEnvelopeChunkCount(plaintextSize: number): number {
  validatePlaintextSize(plaintextSize);
  return Math.ceil(plaintextSize / MEDIA_PLAINTEXT_CHUNK_BYTES);
}

export function encodeMediaEnvelopeHeader(
  header: MediaEnvelopeHeader,
): Uint8Array {
  validatePlaintextSize(header.plaintextSize);
  if (header.chunkCount !== mediaEnvelopeChunkCount(header.plaintextSize) ||
      !Number.isSafeInteger(header.keyVersion) || header.keyVersion < 0 ||
      header.keyVersion > 0xffff_ffff || header.noncePrefix.byteLength !== 8) {
    throw new Error("invalid_media_envelope");
  }
  const attempt = uuidBytes(header.physicalAttemptId);
  if (attempt === null) throw new Error("invalid_media_envelope");
  const bytes = new Uint8Array(envelopeHeaderBytes);
  bytes.set(envelopeMagic, 0);
  const view = new DataView(bytes.buffer);
  view.setUint8(4, 1);
  view.setUint8(5, 1);
  view.setUint16(6, envelopeHeaderBytes);
  view.setUint32(8, MEDIA_PLAINTEXT_CHUNK_BYTES);
  view.setBigUint64(12, BigInt(header.plaintextSize));
  view.setUint32(20, header.chunkCount);
  view.setUint32(24, header.keyVersion);
  bytes.set(attempt, 28);
  bytes.set(header.noncePrefix, 44);
  return bytes;
}

export function decodeMediaEnvelopeHeader(bytes: Uint8Array): MediaEnvelopeHeader {
  if (bytes.byteLength !== envelopeHeaderBytes ||
      !envelopeMagic.every((byte, index) => bytes[index] === byte)) {
    throw new Error("invalid_media_envelope");
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const plaintextBig = view.getBigUint64(12);
  if (plaintextBig > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error("invalid_media_envelope");
  }
  const plaintextSize = Number(plaintextBig);
  const chunkCount = view.getUint32(20);
  if (view.getUint8(4) !== 1 || view.getUint8(5) !== 1 ||
      view.getUint16(6) !== envelopeHeaderBytes ||
      view.getUint32(8) !== MEDIA_PLAINTEXT_CHUNK_BYTES ||
      chunkCount !== mediaEnvelopeChunkCount(plaintextSize) ||
      bytes.subarray(52).some((byte) => byte !== 0)) {
    throw new Error("invalid_media_envelope");
  }
  return {
    plaintextSize,
    chunkCount,
    keyVersion: view.getUint32(24),
    physicalAttemptId: bytesUuid(bytes.subarray(28, 44)),
    noncePrefix: bytes.slice(44, 52),
  };
}

export function encodeMediaRecordPrefix(input: {
  type: "data" | "final";
  index: number;
  plaintextLength: number;
}): Uint8Array {
  if (!Number.isSafeInteger(input.index) || input.index < 0 ||
      !Number.isSafeInteger(input.plaintextLength) || input.plaintextLength < 0 ||
      input.plaintextLength > MEDIA_PLAINTEXT_CHUNK_BYTES) {
    throw new Error("invalid_media_envelope");
  }
  const bytes = new Uint8Array(recordPrefixBytes);
  const view = new DataView(bytes.buffer);
  view.setUint8(0, input.type === "data" ? 0 : 1);
  view.setUint8(1, 1);
  view.setUint16(2, recordPrefixBytes);
  view.setUint32(4, input.index);
  view.setUint32(8, input.plaintextLength);
  view.setUint32(12, input.plaintextLength + 16);
  return bytes;
}

export async function createMediaEnvelopeUpload(
  source: ReadableStream<Uint8Array>,
  plaintextSize: number,
  identity: MediaEnvelopeIdentity,
  env: DataKeyEnvironment,
  options: { noncePrefix?: Uint8Array; beforePlaintext?: () => void } = {},
): Promise<MediaEnvelopeUpload> {
  validateIdentity(identity);
  const keyVersion = parseCurrentKeyVersion(env.RELAY_DATA_KEY_VERSION);
  const noncePrefix = options.noncePrefix?.slice() ??
    crypto.getRandomValues(new Uint8Array(8));
  const header = encodeMediaEnvelopeHeader({
    plaintextSize,
    chunkCount: mediaEnvelopeChunkCount(plaintextSize),
    keyVersion,
    physicalAttemptId: identity.physicalAttemptId,
    noncePrefix,
  });
  const keyContext = mediaKeyContext(identity, keyVersion);
  const key = await deriveMediaKey(env.RELAY_DATA_KEYS, keyVersion, keyContext);
  const encodedSize = mediaEnvelopeEncodedSize(plaintextSize);
  const fixed = new FixedLengthStream(encodedSize, {
    highWaterMark: MEDIA_PLAINTEXT_CHUNK_BYTES + 32,
  });
  const reader = source.getReader();
  let writer: WritableStreamDefaultWriter<Uint8Array>;
  try {
    writer = fixed.writable.getWriter();
  } catch (error) {
    reader.releaseLock();
    throw error;
  }
  const pump = startEncryptPump(
    reader,
    fixed.readable,
    writer,
    header,
    keyContext,
    key,
    plaintextSize,
    noncePrefix,
    options.beforePlaintext ?? (() => undefined),
  );
  return {
    body: fixed.readable,
    encodedSize,
    completion: pump.completion,
    cancel: pump.cancel,
  };
}

export async function createMediaEnvelopeDownload(
  source: ReadableStream<Uint8Array>,
  expectedEncodedSize: number,
  expectedPlaintextSize: number,
  expectedSha256: string,
  identity: MediaEnvelopeIdentity,
  env: DataKeyEnvironment,
  options: MediaEnvelopeDownloadOptions = {},
): Promise<MediaEnvelopeDownload> {
  validateIdentity(identity);
  validatePlaintextSize(expectedPlaintextSize);
  if (expectedEncodedSize !== mediaEnvelopeEncodedSize(expectedPlaintextSize) ||
      !/^[0-9a-f]{64}$/.test(expectedSha256)) {
    throw new Error("invalid_media_envelope");
  }
  const output = new FixedLengthStream(expectedPlaintextSize, {
    highWaterMark: MEDIA_PLAINTEXT_CHUNK_BYTES,
  });
  let owner: MediaPumpOwner | null = null;
  const input = new ExactStreamReader(source, () => {
    throwIfAborted(options.signal);
    owner?.throwIfCancellationRequested();
  });
  let writer: WritableStreamDefaultWriter<Uint8Array>;
  try {
    writer = output.writable.getWriter();
  } catch (error) {
    input.release();
    throw error;
  }
  owner = new MediaPumpOwner(
    output.readable,
    writer,
    (reason) => input.cancel(reason),
  );
  const pump = startDecryptPump(
    input,
    owner,
    expectedPlaintextSize,
    expectedSha256,
    identity,
    env,
    options,
  );
  attachAbortSignal(options.signal, pump);
  return {
    body: output.readable,
    completion: pump.completion,
    cancel: pump.cancel,
  };
}

class MediaPumpOwner {
  private completion: Promise<unknown> | null = null;
  private settled = false;
  private reasonFixed = false;
  private fixedReason: unknown;
  private sourceCancellation: Promise<void> | null = null;
  private outputCancellation: Promise<void> | null = null;
  private writerAbort: Promise<void> | null = null;
  private publicCancellation: Promise<void> | null = null;

  constructor(
    private readonly output: ReadableStream<Uint8Array>,
    readonly writer: WritableStreamDefaultWriter<Uint8Array>,
    private readonly cancelSource: (reason: unknown) => Promise<void>,
  ) {}

  bind<T>(completion: Promise<T>): MediaPump<T> {
    this.completion = completion;
    observePromise(completion);
    void completion.then(
      () => {
        this.settled = true;
      },
      () => {
        this.settled = true;
      },
    );
    return {
      completion,
      cancel: (reason) => this.cancel(reason),
    };
  }

  throwIfCancellationRequested(): void {
    if (this.reasonFixed) throw this.fixedReason;
  }

  cancelSourceFromDownstream(reason: unknown): Promise<void> {
    return this.startSourceCancellation(
      this.fixReason(cancellationReason(reason)),
    );
  }

  async cleanupAfterFailure(reason: unknown): Promise<unknown> {
    const fixed = this.fixReason(reason);
    const sourceCancellation = this.startSourceCancellation(fixed);
    const writerAbort = this.startWriterAbort(fixed);
    await settleOperations([
      sourceCancellation,
      writerAbort,
      this.outputCancellation,
    ]);
    return fixed;
  }

  private cancel(reason?: unknown): Promise<void> {
    if (this.publicCancellation !== null) return this.publicCancellation;
    if (this.settled) return Promise.resolve();
    const fixed = this.fixReason(cancellationReason(reason));

    // An unread fixed-length stream can keep the first write pending. Cancel
    // its unlocked readable side before waiting for the writer to abort.
    const sourceCancellation = this.startSourceCancellation(fixed);
    const outputCancellation = this.startOutputCancellation(fixed);
    const writerAbort = this.startWriterAbort(fixed);
    const completion = this.completion;
    this.publicCancellation = (async () => {
      await settleOperations([
        sourceCancellation,
        outputCancellation,
        writerAbort,
        completion,
      ]);
      await settleOperations([
        this.sourceCancellation,
        this.outputCancellation,
        this.writerAbort,
      ]);
    })();
    observePromise(this.publicCancellation);
    return this.publicCancellation;
  }

  private fixReason(reason: unknown): unknown {
    if (!this.reasonFixed) {
      this.reasonFixed = true;
      this.fixedReason = reason;
    }
    return this.fixedReason;
  }

  private startSourceCancellation(reason: unknown): Promise<void> {
    if (this.sourceCancellation === null) {
      this.sourceCancellation = startOperation(() => this.cancelSource(reason));
    }
    return this.sourceCancellation;
  }

  private startOutputCancellation(reason: unknown): Promise<void> | null {
    if (this.outputCancellation === null && !this.output.locked) {
      this.outputCancellation = startOperation(() => this.output.cancel(reason));
    }
    return this.outputCancellation;
  }

  private startWriterAbort(reason: unknown): Promise<void> {
    if (this.writerAbort === null) {
      this.writerAbort = startOperation(() => this.writer.abort(reason));
    }
    return this.writerAbort;
  }
}

function attachAbortSignal(
  signal: AbortSignal | undefined,
  pump: MediaPump<unknown>,
): void {
  if (signal === undefined) return;
  const abort = (): void => {
    observePromise(pump.cancel(abortSignalReason(signal)));
  };
  signal.addEventListener("abort", abort, { once: true });
  if (signal.aborted) abort();
  const remove = (): void => signal.removeEventListener("abort", abort);
  void pump.completion.then(remove, remove);
}

function beforePlaintextWrite(
  options: MediaEnvelopeDownloadOptions,
  owner: MediaPumpOwner,
): void {
  throwIfAborted(options.signal);
  owner.throwIfCancellationRequested();
  options.beforePlaintext?.();
  throwIfAborted(options.signal);
  owner.throwIfCancellationRequested();
}

function throwIfAborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw abortSignalReason(signal);
}

function abortSignalReason(signal: AbortSignal): unknown {
  return cancellationReason(signal.reason);
}

function cancellationReason(reason: unknown): unknown {
  return reason === undefined ? new Error("media_stream_cancelled") : reason;
}

function startOperation(action: () => Promise<void>): Promise<void> {
  let operation: Promise<void>;
  try {
    operation = action();
  } catch (error) {
    operation = Promise.reject(error);
  }
  observePromise(operation);
  return operation;
}

async function settleOperations(
  operations: readonly (Promise<unknown> | null)[],
): Promise<void> {
  await Promise.allSettled(
    operations.filter(
      (operation): operation is Promise<unknown> => operation !== null,
    ),
  );
}

function observePromise(promise: Promise<unknown>): void {
  void promise.catch(() => undefined);
}

function startEncryptPump(
  reader: ReadableStreamDefaultReader<Uint8Array>,
  output: ReadableStream<Uint8Array>,
  writer: WritableStreamDefaultWriter<Uint8Array>,
  header: Uint8Array,
  keyContext: Uint8Array,
  key: CryptoKey,
  plaintextSize: number,
  noncePrefix: Uint8Array,
  beforePlaintext: () => void,
): MediaPump<{ plaintextSize: number; sha256: string }> {
  const owner = new MediaPumpOwner(output, writer, (reason) =>
    reader.cancel(reason));
  const downstream = writer.closed.then(
    () => undefined,
    (reason) => owner.cancelSourceFromDownstream(reason),
  );
  observePromise(downstream);
  const completion = encryptPump(
    reader,
    writer,
    header,
    keyContext,
    key,
    plaintextSize,
    noncePrefix,
    owner,
    beforePlaintext,
  );
  return owner.bind(completion);
}

async function encryptPump(
  reader: ReadableStreamDefaultReader<Uint8Array>,
  writer: WritableStreamDefaultWriter<Uint8Array>,
  header: Uint8Array,
  keyContext: Uint8Array,
  key: CryptoKey,
  plaintextSize: number,
  noncePrefix: Uint8Array,
  owner: MediaPumpOwner,
  beforePlaintext: () => void,
): Promise<{ plaintextSize: number; sha256: string }> {
  const hash = createHash("sha256");
  const partial = new Uint8Array(MEDIA_PLAINTEXT_CHUNK_BYTES);
  let partialLength = 0;
  let total = 0;
  let index = 0;
  try {
    beforePlaintext();
    await writer.write(header);
    while (true) {
      beforePlaintext();
      const result = await reader.read();
      beforePlaintext();
      if (result.done) {
        owner.throwIfCancellationRequested();
        break;
      }
      if (!(result.value instanceof Uint8Array) || result.value.byteLength === 0) {
        continue;
      }
      let offset = 0;
      while (offset < result.value.byteLength) {
        const take = Math.min(
          MEDIA_PLAINTEXT_CHUNK_BYTES - partialLength,
          result.value.byteLength - offset,
        );
        const slice = result.value.subarray(offset, offset + take);
        hash.update(slice);
        partial.set(slice, partialLength);
        partialLength += take;
        offset += take;
        total += take;
        if (total > plaintextSize) throw new Error("media_body_length_mismatch");
        if (partialLength === MEDIA_PLAINTEXT_CHUNK_BYTES) {
          await writeSealedRecord(
            writer,
            "data",
            index++,
            partial,
            header,
            keyContext,
            key,
            noncePrefix,
            beforePlaintext,
          );
          partialLength = 0;
        }
      }
    }
    if (total !== plaintextSize) throw new Error("media_body_length_mismatch");
    if (partialLength > 0) {
      await writeSealedRecord(
        writer,
        "data",
        index++,
        partial.subarray(0, partialLength),
        header,
        keyContext,
        key,
        noncePrefix,
        beforePlaintext,
      );
    }
    const digest = new Uint8Array(hash.digest());
    await writeSealedRecord(
      writer,
      "final",
      index,
      digest,
      header,
      keyContext,
      key,
      noncePrefix,
      beforePlaintext,
    );
    await writer.close();
    return { plaintextSize: total, sha256: hex(digest) };
  } catch (error) {
    const reason = await owner.cleanupAfterFailure(error);
    throw reason;
  } finally {
    reader.releaseLock();
    writer.releaseLock();
  }
}

function startDecryptPump(
  input: ExactStreamReader,
  owner: MediaPumpOwner,
  expectedPlaintextSize: number,
  expectedSha256: string,
  identity: MediaEnvelopeIdentity,
  env: DataKeyEnvironment,
  options: MediaEnvelopeDownloadOptions,
): MediaPump<{ plaintextSize: number; sha256: string }> {
  const writer = owner.writer;
  const downstream = writer.closed.then(
    () => undefined,
    (reason) => owner.cancelSourceFromDownstream(reason),
  );
  observePromise(downstream);
  const completion = decryptPump(
    input,
    writer,
    expectedPlaintextSize,
    expectedSha256,
    identity,
    env,
    options,
    owner,
  );
  return owner.bind(completion);
}

async function decryptPump(
  input: ExactStreamReader,
  writer: WritableStreamDefaultWriter<Uint8Array>,
  expectedPlaintextSize: number,
  expectedSha256: string,
  identity: MediaEnvelopeIdentity,
  env: DataKeyEnvironment,
  options: MediaEnvelopeDownloadOptions,
  owner: MediaPumpOwner,
): Promise<{ plaintextSize: number; sha256: string }> {
  const hash = createHash("sha256");
  try {
    const headerBytes = await input.readExactly(envelopeHeaderBytes);
    const header = decodeMediaEnvelopeHeader(headerBytes);
    if (header.plaintextSize !== expectedPlaintextSize ||
        header.physicalAttemptId !== identity.physicalAttemptId) {
      throw new Error("invalid_media_envelope");
    }
    const keyContext = mediaKeyContext(identity, header.keyVersion);
    const key = await deriveMediaKey(
      env.RELAY_DATA_KEYS,
      header.keyVersion,
      keyContext,
    );
    let total = 0;
    // Keep the native body short until object-wide integrity is proven.
    let finalPlaintext: Uint8Array | null = null;
    for (let index = 0; index < header.chunkCount; index++) {
      const expectedLength = Math.min(
        MEDIA_PLAINTEXT_CHUNK_BYTES,
        expectedPlaintextSize - total,
      );
      const plaintext = await readSealedRecord(
        input,
        "data",
        index,
        expectedLength,
        headerBytes,
        keyContext,
        key,
        header.noncePrefix,
      );
      hash.update(plaintext);
      total += plaintext.byteLength;
      if (index === header.chunkCount - 1) {
        finalPlaintext = plaintext;
      } else {
        beforePlaintextWrite(options, owner);
        await writer.write(plaintext);
      }
    }
    const sealedDigest = await readSealedRecord(
      input,
      "final",
      header.chunkCount,
      finalDigestBytes,
      headerBytes,
      keyContext,
      key,
      header.noncePrefix,
    );
    await input.requireEof();
    const computed = new Uint8Array(hash.digest());
    const expected = hexBytes(expectedSha256);
    if (expected === null ||
        !crypto.subtle.timingSafeEqual(computed, sealedDigest) ||
        !crypto.subtle.timingSafeEqual(computed, expected)) {
      throw new Error("invalid_media_envelope");
    }
    if (finalPlaintext === null) throw new Error("invalid_media_envelope");
    beforePlaintextWrite(options, owner);
    await writer.write(finalPlaintext);
    await writer.close();
    return { plaintextSize: total, sha256: expectedSha256 };
  } catch (error) {
    const reason = await owner.cleanupAfterFailure(error);
    throw reason;
  } finally {
    writer.releaseLock();
  }
}

async function writeSealedRecord(
  writer: WritableStreamDefaultWriter<Uint8Array>,
  type: "data" | "final",
  index: number,
  plaintext: Uint8Array,
  header: Uint8Array,
  keyContext: Uint8Array,
  key: CryptoKey,
  noncePrefix: Uint8Array,
  beforePlaintext: () => void,
): Promise<void> {
  const prefix = encodeMediaRecordPrefix({
    type,
    index,
    plaintextLength: plaintext.byteLength,
  });
  const sealed = await crypto.subtle.encrypt(
    {
      name: "AES-GCM",
      iv: recordNonce(noncePrefix, index),
      additionalData: recordAad(keyContext, header, prefix),
      tagLength: 128,
    },
    key,
    plaintext,
  );
  beforePlaintext();
  await writer.write(prefix);
  beforePlaintext();
  await writer.write(new Uint8Array(sealed));
}

async function readSealedRecord(
  input: ExactStreamReader,
  type: "data" | "final",
  index: number,
  expectedPlaintextLength: number,
  header: Uint8Array,
  keyContext: Uint8Array,
  key: CryptoKey,
  noncePrefix: Uint8Array,
): Promise<Uint8Array> {
  const prefix = await input.readExactly(recordPrefixBytes);
  const view = new DataView(prefix.buffer, prefix.byteOffset, prefix.byteLength);
  if (view.getUint8(0) !== (type === "data" ? 0 : 1) ||
      view.getUint8(1) !== 1 || view.getUint16(2) !== recordPrefixBytes ||
      view.getUint32(4) !== index ||
      view.getUint32(8) !== expectedPlaintextLength ||
      view.getUint32(12) !== expectedPlaintextLength + 16) {
    throw new Error("invalid_media_envelope");
  }
  const sealed = await input.readExactly(expectedPlaintextLength + 16);
  try {
    return new Uint8Array(await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: recordNonce(noncePrefix, index),
        additionalData: recordAad(keyContext, header, prefix),
        tagLength: 128,
      },
      key,
      sealed,
    ));
  } catch (error) {
    void error;
    throw new Error("invalid_media_envelope");
  }
}

class ExactStreamReader {
  private readonly reader: ReadableStreamDefaultReader<Uint8Array>;
  private current = new Uint8Array(0);
  private offset = 0;
  private ended = false;
  private released = false;
  private cancellation: Promise<void> | null = null;

  constructor(
    stream: ReadableStream<Uint8Array>,
    private readonly beforeRead: () => void = () => undefined,
  ) {
    this.reader = stream.getReader();
  }

  async readExactly(length: number): Promise<Uint8Array> {
    this.beforeRead();
    const output = new Uint8Array(length);
    let written = 0;
    while (written < length) {
      if (this.offset >= this.current.byteLength) {
        this.beforeRead();
        const result = await this.reader.read();
        if (result.done) {
          this.ended = true;
          this.release();
          throw new Error("invalid_media_envelope");
        }
        this.current = result.value;
        this.offset = 0;
        if (this.current.byteLength === 0) continue;
      }
      const take = Math.min(length - written, this.current.byteLength - this.offset);
      output.set(this.current.subarray(this.offset, this.offset + take), written);
      this.offset += take;
      written += take;
    }
    return output;
  }

  async requireEof(): Promise<void> {
    this.beforeRead();
    if (this.offset < this.current.byteLength) {
      throw new Error("invalid_media_envelope");
    }
    if (this.ended) return;
    this.beforeRead();
    const result = await this.reader.read();
    if (!result.done) throw new Error("invalid_media_envelope");
    this.ended = true;
    this.release();
  }

  async cancel(reason: unknown): Promise<void> {
    if (this.cancellation !== null) {
      await this.cancellation;
      return;
    }
    if (this.ended) {
      this.release();
      return;
    }
    this.cancellation = this.cancelOnce(reason);
    void this.cancellation.catch((error) => {
      void error;
    });
    await this.cancellation;
  }

  private async cancelOnce(reason: unknown): Promise<void> {
    try {
      await this.reader.cancel(reason);
    } finally {
      this.ended = true;
      this.release();
    }
  }

  release(): void {
    if (this.released) return;
    this.released = true;
    this.reader.releaseLock();
  }
}

function mediaKeyContext(
  identity: MediaEnvelopeIdentity,
  keyVersion: number,
): Uint8Array {
  return concat([
    lp32(encoder.encode("unbound-hermes-media-context:v1")),
    uint32(keyVersion),
    lp32(encoder.encode(identity.accountId)),
    lp32(encoder.encode(identity.accountGeneration)),
    lp32(encoder.encode(identity.gatewayId)),
    lp32(encoder.encode(identity.gatewayGeneration)),
    lp32(encoder.encode(identity.mediaId)),
    Uint8Array.of(identity.direction === "app_to_hermes" ? 1 : 2),
    uuidBytes(identity.physicalAttemptId)!,
  ]);
}

function recordAad(
  keyContext: Uint8Array,
  header: Uint8Array,
  prefix: Uint8Array,
): Uint8Array {
  return concat([
    lp32(encoder.encode("unbound-hermes-media-record-aad:v1")),
    lp32(keyContext),
    lp32(header),
    prefix,
  ]);
}

async function deriveMediaKey(
  serializedKeys: string,
  keyVersion: number,
  keyContext: Uint8Array,
): Promise<CryptoKey> {
  const master = dataKey(serializedKeys, keyVersion);
  const imported = await crypto.subtle.importKey("raw", master, "HKDF", false, [
    "deriveKey",
  ]);
  return crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt: await crypto.subtle.digest("SHA-256", keyContext),
      info: encoder.encode("unbound-hermes-media-object-key:v1"),
    },
    imported,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

function dataKey(serialized: string, version: number): Uint8Array {
  let parsed: unknown;
  try {
    parsed = JSON.parse(serialized);
  } catch (error) {
    void error;
    throw new Error("invalid_data_keys");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("invalid_data_keys");
  }
  const encoded = Reflect.get(parsed, String(version));
  if (typeof encoded !== "string") throw new Error("missing_data_key_version");
  const bytes = strictBase64UrlBytes(encoded);
  if (bytes === null || bytes.byteLength !== 32) {
    throw new Error("invalid_data_key");
  }
  return bytes;
}

function strictBase64UrlBytes(value: string): Uint8Array | null {
  if (!/^[A-Za-z0-9_-]+$/.test(value) || value.length % 4 === 1) return null;
  try {
    const base64 = value.replaceAll("-", "+").replaceAll("_", "/");
    const binary = atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, "="));
    const bytes = Uint8Array.from(binary, (character) => character.charCodeAt(0));
    const canonical = btoa(String.fromCharCode(...bytes))
      .replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
    return canonical === value ? bytes : null;
  } catch (error) {
    void error;
    return null;
  }
}

function recordNonce(prefix: Uint8Array, index: number): Uint8Array {
  const nonce = new Uint8Array(12);
  nonce.set(prefix);
  new DataView(nonce.buffer).setUint32(8, index);
  return nonce;
}

function lp32(bytes: Uint8Array): Uint8Array {
  return concat([uint32(bytes.byteLength), bytes]);
}

function uint32(value: number): Uint8Array {
  const bytes = new Uint8Array(4);
  new DataView(bytes.buffer).setUint32(0, value);
  return bytes;
}

function concat(parts: readonly Uint8Array[]): Uint8Array {
  const length = parts.reduce((sum, part) => sum + part.byteLength, 0);
  const result = new Uint8Array(length);
  let offset = 0;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.byteLength;
  }
  return result;
}

function uuidBytes(value: string): Uint8Array | null {
  const hexValue = value.replaceAll("-", "");
  if (!/^[0-9a-f]{32}$/i.test(hexValue)) return null;
  return Uint8Array.from(
    hexValue.match(/../g)!,
    (pair) => Number.parseInt(pair, 16),
  );
}

function bytesUuid(value: Uint8Array): string {
  const valueHex = hex(value);
  return `${valueHex.slice(0, 8)}-${valueHex.slice(8, 12)}-${valueHex.slice(12, 16)}-${valueHex.slice(16, 20)}-${valueHex.slice(20)}`;
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function hexBytes(value: string): Uint8Array | null {
  if (!/^[0-9a-f]{64}$/.test(value)) return null;
  return Uint8Array.from(value.match(/../g)!, (pair) => Number.parseInt(pair, 16));
}

function parseCurrentKeyVersion(value: string): number {
  if (!/^(?:0|[1-9]\d{0,8})$/.test(value)) {
    throw new Error("invalid_data_key_version");
  }
  return Number(value);
}

function validatePlaintextSize(value: number): void {
  if (!Number.isSafeInteger(value) || value < MIN_MEDIA_PLAINTEXT_BYTES ||
      value > MAX_MEDIA_PLAINTEXT_BYTES) {
    throw new Error("invalid_media_size");
  }
}

function validateIdentity(value: MediaEnvelopeIdentity): void {
  if (value.accountId.length === 0 || value.accountGeneration.length === 0 ||
      value.gatewayId.length === 0 || value.gatewayGeneration.length === 0 ||
      value.mediaId.length === 0 || uuidBytes(value.physicalAttemptId) === null ||
      (value.direction !== "app_to_hermes" &&
        value.direction !== "hermes_to_app")) {
    throw new Error("invalid_media_identity");
  }
}
