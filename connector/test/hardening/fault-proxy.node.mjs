// SPDX-License-Identifier: MIT
import { readFileSync } from 'node:fs';
import { createServer, request as httpsRequest } from 'node:https';
let backendPort, mode = 'normal', targetId, proxy;
let sockets;
process.on('message', async message => {
  if (message.kind === 'init') {
    const tls = { key: readFileSync(message.key, 'utf8'), cert: readFileSync(message.cert, 'utf8') };
    sockets = new Set();
    proxy = createServer(tls, (incoming, outgoing) => {
      if (mode === "503" || mode === "block_blobs") { outgoing.writeHead(503); outgoing.end(); return; }
      const request = httpsRequest({ hostname: "127.0.0.1", port: backendPort, path: incoming.url, method: incoming.method, headers: incoming.headers, ca: tls.cert, agent: false }, response => {
        outgoing.writeHead(response.statusCode, response.headers); response.pipe(outgoing);
      });
      request.on("error", () => { outgoing.writeHead(503); outgoing.end(); });
      incoming.pipe(request);
    });
    proxy.on("upgrade", (incoming, downstream, head) => {
      if (mode === "503") { downstream.end("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n"); return; }
      sockets.add(downstream); downstream.on("close", () => sockets.delete(downstream));
      const request = httpsRequest({ hostname: "127.0.0.1", port: backendPort, path: incoming.url, headers: incoming.headers, ca: tls.cert, agent: false });
      request.on("error", () => downstream.destroy());
      request.on("upgrade", (response, upstream, initial) => {
        sockets.add(upstream); upstream.on("close", () => sockets.delete(upstream));
        downstream.write(`HTTP/1.1 101 Switching Protocols\r\n${Object.entries(response.headers).map(([name, value]) => `${name}: ${value}`).join("\r\n")}\r\n\r\n`);
        if (head.length) upstream.write(head);
        let authenticated = false;
        downstream.on('data', data => {
          if (mode === 'hold_send' && authenticated) return;
          upstream.write(data);
        });
        let buffered = Buffer.alloc(0);
        const receive = (data) => {
          buffered = Buffer.concat([buffered, data]);
          while (buffered.length >= 2) {
            let length = buffered[1] & 127, offset = 2;
            if (length === 126) { if (buffered.length < 4) return; length = buffered.readUInt16BE(2); offset = 4; }
            if (length === 127) { if (buffered.length < 10) return; length = Number(buffered.readBigUInt64BE(2)); offset = 10; }
            if (length > 1048576) { downstream.destroy(); upstream.destroy(); return; }
            if (buffered.length < offset + length) return;
            const wire = buffered.subarray(0, offset + length), opcode = wire[0] & 15;
            buffered = buffered.subarray(offset + length);
            const frame = opcode === 1 ? JSON.parse(wire.subarray(offset).toString()) : null;
            if (frame?.type === "authenticated") authenticated = true;
            const targeted = frame?.type === "stored" && (!targetId || frame.id === targetId);
            if (targeted && mode === "close_wss") { downstream.destroy(); upstream.destroy(); return; }
            if (targeted && mode === "drop_committed_reply") {
              process.send({ kind: "reply_dropped", id: frame.id });
              continue;
            }
            if (frame?.type === "batch" && mode === "hang_reads") continue;
            downstream.write(wire);
          }
        };
        upstream.on("data", receive); if (initial.length) receive(initial);
        upstream.on("error", () => downstream.destroy());
        downstream.on("error", () => upstream.destroy());
        upstream.on("end", () => downstream.end());
        downstream.on("close", () => upstream.destroy());
      });
      request.end();
    });

    await new Promise(resolve => proxy.listen(0, '127.0.0.1', resolve));
    process.send({kind: 'ready', port: proxy.address().port});
  } else if (message.kind === 'configure') {
    mode = message.mode; targetId = message.targetId; backendPort = message.port; process.send({kind: 'configured'});
  } else if (message.kind === 'disconnect') {
    for (const socket of sockets) socket.destroy(); process.send({kind: 'disconnected'});
  } else if (message.kind === 'stop') {
    for (const socket of sockets) socket.destroy();
    proxy.closeAllConnections();
    proxy.close(() => process.exit(0));
  }
});
