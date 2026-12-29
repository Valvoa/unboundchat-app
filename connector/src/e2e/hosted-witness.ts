// SPDX-License-Identifier: MIT
import type { ConnectorConfig } from "../core/api";

const PINS: Readonly<Record<string, string>> = Object.freeze({
  "hermes.unboundchat.net": "fda3aaec56db86b4fceb488f60485f939366aab607bd4389d9cdde27f7552433",
  "hermes-android-staging.unboundchat.net": "0d2c446adec8000a9842e03cabfb5757685fb37a1ca2ee7c90e9656f2372fdf4",
});

/** These owner-approved pins grant no trust to arbitrary mailbox origins. */
export function hostedWitness(config: ConnectorConfig): { url: string; publicKey: string } | undefined {
  if (config.e2e?.witness) return config.e2e.witness;
  const hosted = config.e2e?.hosted;
  if (!hosted) return undefined;
  const origin = new URL(hosted.url);
  const publicKey = Object.hasOwn(PINS, origin.hostname) ? PINS[origin.hostname] : undefined;
  if (!publicKey || !["wss:", "https:"].includes(origin.protocol) || origin.port || origin.username || origin.password) return undefined;
  return { url: `https://${origin.hostname}/e2e/v1/witness/${encodeURIComponent(hosted.binding)}`, publicKey };
}

export function witnessStatus(config: ConnectorConfig): string {
  const witness = hostedWitness(config);
  return witness ? `${config.e2e?.witness ? "configured" : "hosted"} (${new URL(witness.url).host})` : "required";
}
