// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { decodeManualPairingCode, encodeManualPairingCode } from "./manual-pairing";
const v = await Bun.file(new URL("../../vectors/manual-pairing-v1.json", import.meta.url)).json();
test("manual delivery frozen code round trip", async () => {
  expect(await encodeManualPairingCode(v.value, v.now)).toBe(v.code);
  expect(await decodeManualPairingCode(v.code, v.now)).toEqual(v.value);
  expect(v.code.length).toBeLessThan(260);
});
test("manual code rejects malformed, expired and future capabilities", async () => {
  for (const code of [v.code + "=", v.code.slice(0, -1), v.code.replace("ubp1", "ubp2"), v.code.replace(/.$/, v.code.endsWith("0") ? "1" : "0")]) {
    await expect(decodeManualPairingCode(code, v.now)).rejects.toThrow();
  }
  await expect(decodeManualPairingCode(v.code, v.value.expires)).rejects.toThrow("pair_expired");
  expect(await decodeManualPairingCode(v.code, v.now - 800)).toEqual(v.value);
  expect(await decodeManualPairingCode(v.code, v.now - 60000)).toEqual(v.value);
  await expect(decodeManualPairingCode(v.code, v.now - 61000)).rejects.toMatchObject({ message: "clock_skew", clockSkewMs: 61000 });
  for (const origin of ["http://mailbox.example", "https://mailbox.example/path", "https://u:p@mailbox.example", "https://MAILBOX.example", "https://mailbox.example:443"]) {
    await expect(encodeManualPairingCode({ ...v.value, origin }, v.now)).rejects.toThrow();
  }
});
