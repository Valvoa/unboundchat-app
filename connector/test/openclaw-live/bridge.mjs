// SPDX-License-Identifier: MIT
// Runs only inside the network-less test container. Stdio is the sole bridge.
import http from "node:http";
import readline from "node:readline";
import { createRequire } from "node:module";

const require = createRequire("/usr/local/lib/node_modules/openclaw/package.json");
const WebSocket = require("ws");

const send = value => process.stdout.write(`${JSON.stringify(value)}\n`);
const sockets = new Map();
const requests = new Map();
let next = 0;
http.createServer((req, res) => {
  const chunks = [];
  req.on("data", chunk => chunks.push(chunk));
  req.on("end", () => {
    const id = String(++next);
    requests.set(id, res);
    send({ type: "model", id, path: req.url, body: Buffer.concat(chunks).toString("base64") });
  });
}).listen(18080, "127.0.0.1", () => send({ type: "ready" }));
readline.createInterface({ input: process.stdin }).on("line", line => {
  const p = JSON.parse(line);
  if (p.type === "open") {
    // A fixed allowed Origin exercises pairing instead of the release's
    // shared-secret loopback backend exemption. No external request is made.
    const ws = new WebSocket("ws://127.0.0.1:18789", { headers: { Origin: "http://p8live.local" } });
    sockets.set(p.id, ws);
    ws.on("message", data => send({ type: "frame", id: p.id, data: data.toString() }));
    ws.on("error", error => {
      const status = /^Unexpected server response: (\d{3})$/.exec(error.message)?.[1];
      send({ type: "diagnostic", code: status ? `gateway_ws_http_${status}` : "gateway_ws_transport_error" });
      send({ type: "closed", id: p.id });
    });
    ws.onclose = () => { sockets.delete(p.id); send({ type: "closed", id: p.id }); };
  } else if (p.type === "frame") sockets.get(p.id)?.send(p.data);
  else if (p.type === "media") {
    void (async () => {
      try {
        if (!p.path.startsWith("/api/chat/media/outgoing/") && !p.path.startsWith("/api/artifacts/download/")) throw new Error("live_media_route_denied");
        const res = await fetch(`http://127.0.0.1:18789${p.path}`, { redirect: "error", signal: AbortSignal.timeout(15000) });
        const bytes = await res.arrayBuffer();
        if (bytes.byteLength > 20 * 1024 * 1024) throw new Error("live_media_too_large");
        send({ type: "media", id: p.id, status: res.status, contentType: res.headers.get("content-type"), body: Buffer.from(bytes).toString("base64") });
      } catch (error) { send({ type: "media", id: p.id, status: 502, contentType: "application/octet-stream", body: "" }); }
    })();
  }
  else if (p.type === "close") sockets.get(p.id)?.close();
  else if (p.type === "model_start") {
    requests.get(p.id)?.writeHead(200, { "content-type": "text/event-stream" });
  } else if (p.type === "model_chunk") {
    requests.get(p.id)?.write(Buffer.from(p.body, "base64"));
  } else if (p.type === "model_end") {
    requests.get(p.id)?.end(Buffer.from(p.body, "base64"));
    requests.delete(p.id);
  } else if (p.type === "model") {
    const res = requests.get(p.id);
    if (!res) return;
    requests.delete(p.id);
    res.writeHead(p.status, { "content-type": p.contentType });
    res.end(Buffer.from(p.body, "base64"));
  }
});
