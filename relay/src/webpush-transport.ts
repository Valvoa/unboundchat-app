// SPDX-License-Identifier: MIT
import { connect } from "cloudflare:sockets";

interface WebPushResponse { status: number; retryAfter: string | null }
export type WebPushTransport = (url: URL, address: string, headers: Record<string, string>, body: Uint8Array,
  signal: AbortSignal, settled: () => void) => Promise<WebPushResponse>;

/** Pin the checked DNS address and verify TLS against the original hostname.
 * A second DNS lookup (ordinary fetch) would permit rebinding to a private IP.
 * No redirect is followed, and no endpoint response body is buffered.
 */
export const sendPinnedWebPush: WebPushTransport = async (url, address, headers, body, signal, settled) => {
  const tcp = connect({ hostname: address, port: 443 }, { secureTransport: "starttls", allowHalfOpen: false });
  const socket = tcp.startTls({ expectedServerHostname: url.hostname.replace(/^\[|\]$/g, "") });
  void socket.closed.then(settled, settled);
  const abort = () => { void socket.close().catch(error => {
    console.error(JSON.stringify({ event: "push.transport.failed", errorType: error instanceof Error ? error.name : "unknown", errorCode: "webpush_close_failed" }));
  }); };
  signal.addEventListener("abort", abort, { once: true });
  try {
    if (signal.aborted) { abort(); throw new Error("push_timed_out"); }
    await socket.opened;
    const writer = socket.writable.getWriter();
    const host = url.host;
    const head = `POST ${url.pathname}${url.search} HTTP/1.1\r\nHost: ${host}\r\nConnection: close\r\nContent-Length: ${body.length}\r\n` +
      Object.entries(headers).map(([key, value]) => `${key}: ${value}\r\n`).join("") + "\r\n";
    await writer.write(new TextEncoder().encode(head));
    await writer.write(body);
    const reader = socket.readable.getReader();
    let data = "";
    while (!data.includes("\r\n\r\n")) {
      const next = await reader.read();
      if (next.done) throw new Error("push_response_truncated");
      if (data.length + next.value.length > 8192) throw new Error("push_response_oversized");
      data += new TextDecoder().decode(next.value);
    }
    const code = /^HTTP\/1\.[01] ([1-5][0-9]{2}) /.exec(data);
    if (!code) throw new Error("push_response_invalid");
    const retryAfter = /^retry-after:\s*([0-9]{1,6})\s*$/im.exec(data)?.[1] ?? null;
    return { status: Number(code[1]), retryAfter };
  } finally {
    signal.removeEventListener("abort", abort);
    abort();
  }
};
