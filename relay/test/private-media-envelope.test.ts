// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import {
  createMediaEnvelopeDownload,
  createMediaEnvelopeUpload,
  decodeMediaEnvelopeHeader,
  encodeMediaEnvelopeHeader,
  encodeMediaRecordPrefix,
  mediaEnvelopeEncodedSize,
  type MediaEnvelopeDownload,
  type MediaEnvelopeIdentity,
} from "../src/private-media-envelope";

const env = {
  RELAY_DATA_KEYS: '{"7":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}',
  RELAY_DATA_KEY_VERSION: "7",
};
const identity: MediaEnvelopeIdentity = {
  accountId: "11111111-1111-4111-8111-111111111111",
  accountGeneration: "22222222-2222-4222-8222-222222222222",
  gatewayId: "gw-envelope",
  gatewayGeneration: "33333333-3333-4333-8333-333333333333",
  mediaId: "44444444-4444-4444-8444-444444444444",
  direction: "app_to_hermes",
  physicalAttemptId: "11111111-2222-4333-8444-555555555555",
};

describe("UHMRv1 media envelope", () => {
  it("matches the frozen header, record, nonce inputs, and encoded size", () => {
    const header = encodeMediaEnvelopeHeader({
      plaintextSize: 300_000,
      chunkCount: 2,
      keyVersion: 7,
      physicalAttemptId: identity.physicalAttemptId,
      noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]),
    });
    expect(hex(header)).toBe(
      "55484d52010100400004000000000000000493e00000000200000007111111112222433384445555555555550102030405060708000000000000000000000000",
    );
    expect(decodeMediaEnvelopeHeader(header)).toEqual({
      plaintextSize: 300_000,
      chunkCount: 2,
      keyVersion: 7,
      physicalAttemptId: identity.physicalAttemptId,
      noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]),
    });
    expect(hex(encodeMediaRecordPrefix({
      type: "data",
      index: 0,
      plaintextLength: 262_144,
    }))).toBe("00010010000000000004000000040010");
    expect(hex(encodeMediaRecordPrefix({
      type: "data",
      index: 1,
      plaintextLength: 37_856,
    }))).toBe("0001001000000001000093e0000093f0");
    expect(hex(encodeMediaRecordPrefix({
      type: "final",
      index: 2,
      plaintextLength: 32,
    }))).toBe("01010010000000020000002000000030");
    expect(mediaEnvelopeEncodedSize(300_000)).toBe(300_192);
    expect(mediaEnvelopeEncodedSize(26_214_400)).toBe(26_217_728);
  });

  it.each([1, 262_144, 262_145])(
    "round-trips %i bytes and authenticates the final digest",
    async (size) => {
      const plaintext = patterned(size);
      const encrypted = await encrypt(plaintext);
      const decrypted = await decrypt(encrypted.bytes, encrypted.sha256, size);
      expect(decrypted).toEqual(plaintext);
    },
  );

  it("releases source locks after normal EOF", async () => {
    const plaintext = patterned(262_145);
    const uploadSource = oneChunk(plaintext);
    const upload = await createMediaEnvelopeUpload(
      uploadSource,
      plaintext.byteLength,
      identity,
      env,
      { noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]) },
    );
    const [encryptedBuffer, encryptedResult] = await Promise.all([
      new Response(upload.body).arrayBuffer(),
      upload.completion,
    ]);
    expect(uploadSource.locked).toBe(false);

    const downloadSource = oneChunk(new Uint8Array(encryptedBuffer));
    const download = await createMediaEnvelopeDownload(
      downloadSource,
      encryptedBuffer.byteLength,
      plaintext.byteLength,
      encryptedResult.sha256,
      identity,
      env,
    );
    await Promise.all([
      new Response(download.body).arrayBuffer(),
      download.completion,
    ]);
    expect(downloadSource.locked).toBe(false);
  });

  it("processes one runtime-owned 25 MiB input chunk without another whole-file copy", async () => {
    const plaintext = new Uint8Array(26_214_400);
    plaintext[0] = 1;
    plaintext[plaintext.length - 1] = 2;
    const encrypted = await encrypt(plaintext);
    expect(encrypted.bytes.byteLength).toBe(26_217_728);
    const decrypted = await decrypt(
      encrypted.bytes,
      encrypted.sha256,
      plaintext.byteLength,
    );
    expect(decrypted[0]).toBe(1);
    expect(decrypted[decrypted.length - 1]).toBe(2);
  }, 30_000);

  it("rejects truncation, tampering, extra bytes, and a foreign identity", async () => {
    const plaintext = patterned(262_145);
    const encrypted = await encrypt(plaintext);
    const bad = encrypted.bytes.slice();
    bad[80] = (bad[80] ?? 0) ^ 1;
    for (const candidate of [
      encrypted.bytes.subarray(0, encrypted.bytes.length - 1),
      bad,
      append(encrypted.bytes, Uint8Array.of(0)),
    ]) {
      await expect(decrypt(candidate, encrypted.sha256, plaintext.length))
        .rejects.toThrow("invalid_media_envelope");
    }
    await expect(decrypt(
      encrypted.bytes,
      encrypted.sha256,
      plaintext.length,
      { ...identity, gatewayGeneration: crypto.randomUUID() },
    )).rejects.toThrow("invalid_media_envelope");
  });

  it("rejects reordered, duplicated, and cross-object records", async () => {
    const plaintext = patterned(262_145);
    const encrypted = await encrypt(plaintext);
    const other = await encryptWithIdentity(
      plaintext,
      { ...identity, mediaId: "55555555-5555-4555-8555-555555555555" },
    );
    const firstEnd = 64 + 16 + 262_144 + 16;
    const secondEnd = firstEnd + 16 + 1 + 16;
    const reordered = concatenate([
      encrypted.bytes.subarray(0, 64),
      encrypted.bytes.subarray(firstEnd, secondEnd),
      encrypted.bytes.subarray(64, firstEnd),
      encrypted.bytes.subarray(secondEnd),
    ]);
    const duplicated = concatenate([
      encrypted.bytes.subarray(0, firstEnd),
      encrypted.bytes.subarray(64, firstEnd),
      encrypted.bytes.subarray(secondEnd),
    ]);
    const crossed = encrypted.bytes.slice();
    crossed.set(other.bytes.subarray(64, firstEnd), 64);
    for (const candidate of [reordered, duplicated, crossed]) {
      await expect(decrypt(candidate, encrypted.sha256, plaintext.length))
        .rejects.toThrow("invalid_media_envelope");
    }
  });

  it.each([
    { name: "one-chunk final tag tamper", size: 1, change: "tamper" },
    { name: "multi-chunk final tag tamper", size: 262_145, change: "tamper" },
    { name: "truncated final record", size: 262_145, change: "truncate" },
    { name: "extra EOF byte", size: 262_145, change: "append" },
    { name: "wrong expected SHA", size: 262_145, change: "sha" },
  ])("withholds the last plaintext chunk for $name", async ({ size, change }) => {
    const plaintext = patterned(size);
    const encrypted = await encrypt(plaintext);
    let bytes = encrypted.bytes;
    let sha256 = encrypted.sha256;
    if (change === "tamper") {
      bytes = bytes.slice();
      bytes[bytes.byteLength - 1] =
        (bytes[bytes.byteLength - 1] ?? 0) ^ 1;
    } else if (change === "truncate") {
      bytes = bytes.slice(0, -1);
    } else if (change === "append") {
      bytes = append(bytes, Uint8Array.of(0));
    } else {
      sha256 = sha256 === "0".repeat(64) ? "1".repeat(64) : "0".repeat(64);
    }

    const outcome = await observeRejectedDownload(bytes, sha256, size);

    expect(outcome.plaintextBytes).toBe(
      size > 262_144 ? 262_144 : 0,
    );
    expect(errorMessage(outcome.bodyError)).toBe("invalid_media_envelope");
    expect(errorMessage(outcome.completionError)).toBe(
      "invalid_media_envelope",
    );
    expect(outcome.source.locked).toBe(false);
  });

  it("finishes immediate upload cancellation before its body is read", async () => {
    const source = delayedCancellationSource(new Uint8Array(0));
    const upload = await createMediaEnvelopeUpload(
      source.stream,
      1,
      identity,
      env,
      { noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]) },
    );
    void upload.completion.catch(() => undefined);
    const reason = new Error("consumer_cancelled");

    const cancelled = upload.cancel(reason);
    const duplicateCancel = upload.cancel(new Error("later_cancel"));
    void cancelled.catch(() => undefined);
    expect(duplicateCancel).toBe(cancelled);
    await within(source.cancelRequested, "upload_source_cancel_not_requested");
    expect(source.cancelCount()).toBe(1);
    expect(await isSettled(cancelled)).toBe(false);
    expect(await isSettled(upload.completion)).toBe(false);

    await within(source.cancelSettled, "upload_source_cancel_not_settled");
    await within(cancelled, "upload_consumer_cancel_not_settled");
    await expect(upload.completion).rejects.toBe(reason);
    expect(source.stream.locked).toBe(false);
    expect(upload.body.locked).toBe(false);
  });

  it("cancels an upload after its header and while input is pending", async () => {
    const source = delayedCancellationSource(Uint8Array.of(1));
    const upload = await createMediaEnvelopeUpload(
      source.stream,
      2,
      identity,
      env,
      { noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]) },
    );
    void upload.completion.catch(() => undefined);
    const reader = upload.body.getReader();
    const reason = new Error("consumer_cancelled");
    try {
      const header = await within(reader.read(), "upload_header_not_read");
      expect(header.done).toBe(false);
      expect(header.value?.byteLength).toBe(64);
      await within(source.readPending, "upload_source_read_not_pending");

      const cancelled = upload.cancel(reason);
      void cancelled.catch(() => undefined);
      await within(source.cancelRequested, "upload_source_cancel_not_requested");
      expect(await isSettled(cancelled)).toBe(false);
      expect(await isSettled(upload.completion)).toBe(false);

      await within(source.cancelSettled, "upload_source_cancel_not_settled");
      await within(cancelled, "upload_consumer_cancel_not_settled");
      await expect(upload.completion).rejects.toBe(reason);
      expect(source.cancelCount()).toBe(1);
      expect(source.stream.locked).toBe(false);
    } finally {
      await reader.cancel(reason).catch(() => undefined);
      reader.releaseLock();
    }
  });

  it("aborts a pending final-auth read without leaking the last chunk", async () => {
    const plaintext = patterned(262_145);
    const encrypted = await encrypt(plaintext);
    const firstRecordEnd = 64 + 16 + 262_144 + 16;
    const secondRecordEnd = firstRecordEnd + 16 + 1 + 16;
    const source = delayedCancellationSource(
      encrypted.bytes.slice(0, secondRecordEnd),
    );
    const abort = new AbortController();
    const download = await createMediaEnvelopeDownload(
      source.stream,
      encrypted.bytes.byteLength,
      plaintext.byteLength,
      encrypted.sha256,
      identity,
      env,
      { signal: abort.signal },
    );
    void download.completion.catch(() => undefined);
    const reader = download.body.getReader();
    const reason = new Error("consumer_cancelled");
    try {
      let exposed = 0;
      while (exposed < 262_144) {
        const first = await within(reader.read(), "first_plaintext_not_read");
        if (first.done) throw new Error("first_plaintext_ended_early");
        exposed += first.value.byteLength;
      }
      expect(exposed).toBe(262_144);
      await within(source.readPending, "download_source_read_not_pending");

      abort.abort(reason);
      const cancelled = download.cancel(reason);
      void cancelled.catch(() => undefined);
      await within(source.cancelRequested, "download_source_cancel_not_requested");
      expect(source.cancelCount()).toBe(1);
      expect(await isSettled(cancelled)).toBe(false);
      expect(await isSettled(download.completion)).toBe(false);

      const lastRead = reader.read();
      void lastRead.catch(() => undefined);
      await within(source.cancelSettled, "download_source_cancel_not_settled");
      await within(cancelled, "download_consumer_cancel_not_settled");
      await expect(download.completion).rejects.toBe(reason);
      await expect(lastRead).rejects.toThrow("consumer_cancelled");
      expect(source.cancelCount()).toBe(1);
      expect(source.stream.locked).toBe(false);
    } finally {
      await reader.cancel(reason).catch(() => undefined);
      reader.releaseLock();
    }
  });

  it("does not read an already-aborted download source", async () => {
    const plaintext = Uint8Array.of(1);
    const encrypted = await encrypt(plaintext);
    const source = pullTrackedSource(encrypted.bytes);
    const abort = new AbortController();
    const reason = new Error("consumer_cancelled");
    abort.abort(reason);

    const download = await createMediaEnvelopeDownload(
      source.stream,
      encrypted.bytes.byteLength,
      plaintext.byteLength,
      encrypted.sha256,
      identity,
      env,
      { signal: abort.signal },
    );
    void download.completion.catch(() => undefined);

    await expect(download.completion).rejects.toBe(reason);
    expect(source.pullCount()).toBe(0);
    expect(source.cancelCount()).toBe(1);
    expect(source.stream.locked).toBe(false);
    expect(download.body.locked).toBe(false);
  });

  it.each([
    {
      name: "before its first write",
      size: 262_145,
      rejectAt: 1,
      exposed: 0,
    },
    {
      name: "after one streamed chunk",
      size: 262_145,
      rejectAt: 2,
      exposed: 262_144,
    },
  ])("errors output when beforePlaintext rejects $name", async ({
    size,
    rejectAt,
    exposed,
  }) => {
    const plaintext = patterned(size);
    const encrypted = await encrypt(plaintext);
    const cancellationSource = rejectAt === 1
      ? delayedCancellationSource(
        encrypted.bytes.slice(0, 64 + 16 + 262_144 + 16),
      )
      : null;
    const source = cancellationSource?.stream ?? oneChunk(encrypted.bytes);
    const reason = new Error("plaintext_guard_rejected");
    let guardCalls = 0;
    const download = await createMediaEnvelopeDownload(
      source,
      encrypted.bytes.byteLength,
      plaintext.byteLength,
      encrypted.sha256,
      identity,
      env,
      {
        beforePlaintext() {
          guardCalls += 1;
          if (guardCalls === rejectAt) throw reason;
        },
      },
    );

    const consuming = consumeDownload(download);
    void consuming.catch(() => undefined);
    if (cancellationSource !== null) {
      await within(
        cancellationSource.cancelRequested,
        "guard_source_cancel_not_requested",
      );
      expect(await isSettled(download.completion)).toBe(false);
      await within(
        cancellationSource.cancelSettled,
        "guard_source_cancel_not_settled",
      );
    }
    const outcome = await consuming;

    expect(outcome.plaintextBytes).toBe(exposed);
    expect(errorMessage(outcome.bodyError)).toBe(reason.message);
    expect(outcome.completionError).toBe(reason);
    expect(guardCalls).toBe(rejectAt);
    if (cancellationSource !== null) {
      expect(cancellationSource.cancelCount()).toBe(1);
    }
    expect(source.locked).toBe(false);
  });
});

async function encrypt(plaintext: Uint8Array): Promise<{
  bytes: Uint8Array;
  sha256: string;
}> {
  const upload = await createMediaEnvelopeUpload(
    oneChunk(plaintext),
    plaintext.byteLength,
    identity,
    env,
    { noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]) },
  );
  const [buffer, completed] = await Promise.all([
    new Response(upload.body).arrayBuffer(),
    upload.completion,
  ]);
  return { bytes: new Uint8Array(buffer), sha256: completed.sha256 };
}

async function encryptWithIdentity(
  plaintext: Uint8Array,
  envelopeIdentity: MediaEnvelopeIdentity,
): Promise<{ bytes: Uint8Array; sha256: string }> {
  const upload = await createMediaEnvelopeUpload(
    oneChunk(plaintext),
    plaintext.byteLength,
    envelopeIdentity,
    env,
    { noncePrefix: Uint8Array.from([1, 2, 3, 4, 5, 6, 7, 8]) },
  );
  const [buffer, completed] = await Promise.all([
    new Response(upload.body).arrayBuffer(),
    upload.completion,
  ]);
  return { bytes: new Uint8Array(buffer), sha256: completed.sha256 };
}

async function decrypt(
  bytes: Uint8Array,
  sha256: string,
  plaintextSize: number,
  envelopeIdentity = identity,
): Promise<Uint8Array> {
  const download = await createMediaEnvelopeDownload(
    oneChunk(bytes),
    bytes.byteLength,
    plaintextSize,
    sha256,
    envelopeIdentity,
    env,
  );
  const [buffer] = await Promise.all([
    new Response(download.body).arrayBuffer(),
    download.completion,
  ]);
  return new Uint8Array(buffer);
}

async function observeRejectedDownload(
  bytes: Uint8Array,
  sha256: string,
  plaintextSize: number,
): Promise<{
  plaintextBytes: number;
  bodyError: unknown;
  completionError: unknown;
  source: ReadableStream<Uint8Array>;
}> {
  const source = oneChunk(bytes);
  const download = await createMediaEnvelopeDownload(
    source,
    mediaEnvelopeEncodedSize(plaintextSize),
    plaintextSize,
    sha256,
    identity,
    env,
  );
  const outcome = await consumeDownload(download);
  return { ...outcome, source };
}

async function consumeDownload(download: MediaEnvelopeDownload): Promise<{
  plaintextBytes: number;
  bodyError: unknown;
  completionError: unknown;
}> {
  const completionOutcome = download.completion.then(
    () => ({ error: undefined }),
    (error: unknown) => ({ error }),
  );
  const reader = download.body.getReader();
  let plaintextBytes = 0;
  let bodyError: unknown;
  try {
    while (true) {
      const item = await reader.read();
      if (item.done) break;
      plaintextBytes += item.value.byteLength;
    }
  } catch (error) {
    bodyError = error;
  } finally {
    reader.releaseLock();
  }
  const completionError = (await completionOutcome).error;
  return { plaintextBytes, bodyError, completionError };
}

function oneChunk(value: Uint8Array): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(value);
      controller.close();
    },
  });
}

function delayedCancellationSource(prefix: Uint8Array): {
  stream: ReadableStream<Uint8Array>;
  readPending: Promise<void>;
  cancelRequested: Promise<void>;
  cancelSettled: Promise<void>;
  cancelCount: () => number;
} {
  let markReadPending: () => void = () => undefined;
  let markCancelRequested: () => void = () => undefined;
  let markCancelSettled: () => void = () => undefined;
  let settlePendingPull: () => void = () => undefined;
  let cancelCount = 0;
  const readPending = new Promise<void>((resolve) => {
    markReadPending = resolve;
  });
  const cancelRequested = new Promise<void>((resolve) => {
    markCancelRequested = resolve;
  });
  const cancelSettled = new Promise<void>((resolve) => {
    markCancelSettled = resolve;
  });
  return {
    stream: new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(prefix);
      },
      pull(): Promise<void> {
        markReadPending();
        return new Promise<void>((resolve) => {
          settlePendingPull = resolve;
        });
      },
      async cancel() {
        cancelCount += 1;
        markCancelRequested();
        await new Promise<void>((resolve) => {
          setTimeout(resolve, 200);
        });
        settlePendingPull();
        markCancelSettled();
      },
    }, { highWaterMark: 0 }),
    readPending,
    cancelRequested,
    cancelSettled,
    cancelCount: () => cancelCount,
  };
}

function pullTrackedSource(value: Uint8Array): {
  stream: ReadableStream<Uint8Array>;
  pullCount: () => number;
  cancelCount: () => number;
} {
  let pulls = 0;
  let cancels = 0;
  return {
    stream: new ReadableStream<Uint8Array>({
      pull(controller) {
        pulls += 1;
        controller.enqueue(value);
        controller.close();
      },
      cancel() {
        cancels += 1;
      },
    }, { highWaterMark: 0 }),
    pullCount: () => pulls,
    cancelCount: () => cancels,
  };
}

async function isSettled(promise: PromiseLike<unknown>): Promise<boolean> {
  const marker = Symbol("pending");
  return await Promise.race([
    Promise.resolve(promise).then(
      () => true,
      () => true,
    ),
    new Promise<typeof marker>((resolve) => {
      setTimeout(() => resolve(marker), 20);
    }),
  ]) !== marker;
}

async function within<T>(promise: PromiseLike<T>, message: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error(message)), 500);
    void Promise.resolve(promise).then(
      (value) => {
        clearTimeout(timeout);
        resolve(value);
      },
      (error: unknown) => {
        clearTimeout(timeout);
        reject(error);
      },
    );
  });
}

function patterned(length: number): Uint8Array {
  return Uint8Array.from({ length }, (_, index) => index % 251);
}

function append(left: Uint8Array, right: Uint8Array): Uint8Array {
  const value = new Uint8Array(left.length + right.length);
  value.set(left);
  value.set(right, left.length);
  return value;
}

function concatenate(parts: readonly Uint8Array[]): Uint8Array {
  const value = new Uint8Array(
    parts.reduce((length, part) => length + part.byteLength, 0),
  );
  let offset = 0;
  for (const part of parts) {
    value.set(part, offset);
    offset += part.byteLength;
  }
  return value;
}

function hex(value: Uint8Array): string {
  return Array.from(value, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function errorMessage(error: unknown): string | undefined {
  return error instanceof Error ? error.message : undefined;
}
