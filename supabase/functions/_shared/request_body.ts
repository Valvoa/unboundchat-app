// SPDX-License-Identifier: MIT
export const DEFAULT_MAX_REQUEST_BYTES = 16 * 1024;

export type RequestBodyErrorCode =
  | "INVALID_CONTENT_LENGTH"
  | "INVALID_JSON"
  | "INVALID_UTF8"
  | "REQUEST_TOO_LARGE";

export class RequestBodyError extends Error {
  constructor(readonly code: RequestBodyErrorCode) {
    super(code);
    this.name = "RequestBodyError";
  }
}

function assertLimit(maxBytes: number): void {
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 0) {
    throw new RangeError("maxBytes must be a non-negative safe integer");
  }
}

function declaredContentLength(request: Request): number | null {
  const value = request.headers.get("content-length");
  if (value === null) return null;
  if (!/^(0|[1-9][0-9]*)$/.test(value)) {
    throw new RequestBodyError("INVALID_CONTENT_LENGTH");
  }
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed)) {
    throw new RequestBodyError("INVALID_CONTENT_LENGTH");
  }
  return parsed;
}

/**
 * Reads a request body while enforcing the byte budget against both the
 * untrusted Content-Length header and the bytes that actually arrive.
 */
export async function readBoundedBytes(
  request: Request,
  maxBytes = DEFAULT_MAX_REQUEST_BYTES,
): Promise<Uint8Array> {
  assertLimit(maxBytes);
  const declared = declaredContentLength(request);
  if (declared !== null && declared > maxBytes) {
    throw new RequestBodyError("REQUEST_TOO_LARGE");
  }
  if (request.body === null) return new Uint8Array();

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let byteCount = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value.byteLength > maxBytes - byteCount) {
        await reader.cancel();
        throw new RequestBodyError("REQUEST_TOO_LARGE");
      }
      byteCount += value.byteLength;
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  const body = new Uint8Array(byteCount);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return body;
}

export async function readBoundedText(
  request: Request,
  maxBytes = DEFAULT_MAX_REQUEST_BYTES,
): Promise<string> {
  const body = await readBoundedBytes(request, maxBytes);
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(body);
  } catch {
    throw new RequestBodyError("INVALID_UTF8");
  }
}

export async function readBoundedJson(
  request: Request,
  maxBytes = DEFAULT_MAX_REQUEST_BYTES,
): Promise<unknown> {
  let text: string;
  try {
    text = await readBoundedText(request, maxBytes);
  } catch (error) {
    if (error instanceof RequestBodyError && error.code === "INVALID_UTF8") {
      throw new RequestBodyError("INVALID_JSON");
    }
    throw error;
  }
  try {
    return JSON.parse(text);
  } catch {
    throw new RequestBodyError("INVALID_JSON");
  }
}
