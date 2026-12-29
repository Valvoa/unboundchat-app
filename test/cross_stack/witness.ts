// SPDX-License-Identifier: MIT
import { readFileSync, writeFileSync, existsSync, renameSync } from "node:fs";
import { join } from "node:path";
import { C, cat, hex, unhex, sha, sign, verify, random, publicKey } from "../../connector/src/e2e/crypto";
import { domain } from "../../connector/src/e2e/wire";

const [root, port] = process.argv.slice(2);
if (!root || !port) throw Error("harness_inputs_missing");
const seed = random(32), publicKeyHex = hex(publicKey("Ed25519", seed));
const path = join(root, "witness-ledger.json");
let records: any[] = existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : [];
const server = Bun.serve({ hostname: "127.0.0.1", port: Number(port), async fetch(request) {
  try {
    const input = await request.json() as any, body = input.body;
    const list = await (await fetch(`http://127.0.0.1:${process.env.CROSS_STACK_CONTROL_PORT}/list`)).json() as any;
    if (!verify(unhex(list.body.connector.sign_key), cat(domain("ledger-witness-request"), C(body)), unhex(input.signature))) throw Error("witness_signature_refused");
    if (Math.abs(body.time - Date.now()) > 60000) throw Error("witness_time_refused");
    if (body.operation === "mirror") {
      const old = records[body.record.seq - 1];
      if (old) { if (old.hash !== body.hash) throw Error("witness_conflict"); }
      else {
        const previous = records.at(-1)?.hash ?? "00".repeat(32);
        if (body.record.seq !== records.length + 1 || body.previousHash !== previous || body.hash !== hex(sha(cat(unhex(previous), C(body.record))))) throw Error("witness_conflict");
        records.push({ hash: body.hash });
        writeFileSync(path, JSON.stringify(records), { mode: 0o600 });
      }
    }
    const through = body.operation === "mirror" ? body.record.seq : records.length;
    const checkpoint = { v: 1, binding: body.binding, ledgerThrough: through, ledgerHash: records[through - 1]?.hash ?? "00".repeat(32), list_hash: hex(sha(C(list))), epoch: list.body.epoch };
    return Response.json({ body: checkpoint, signature: hex(sign(seed, cat(domain("ledger-checkpoint"), C(checkpoint)))) });
  } catch (error) { return Response.json({ code: "witness_refused" }, { status: 409 }); }
} });
writeFileSync(join(root, "witness.json.new"), JSON.stringify({ url: `http://127.0.0.1:${server.port}/`, publicKey: publicKeyHex }), { mode: 0o600 });
renameSync(join(root, "witness.json.new"), join(root, "witness.json"));
process.on("SIGTERM", () => { void server.stop(true).then(() => process.exit(0)); });
