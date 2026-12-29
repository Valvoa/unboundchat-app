// SPDX-License-Identifier: MIT
export const testFid = "c123456789012345678901";

let cachedServiceAccount: Promise<string> | undefined;

export async function serviceAccountJson(): Promise<string> {
  cachedServiceAccount ??= createServiceAccountJson();
  return cachedServiceAccount;
}

async function createServiceAccountJson(): Promise<string> {
  const pair = await crypto.subtle.generateKey(
    {
      name: "RSASSA-PKCS1-v1_5",
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: "SHA-256",
    },
    true,
    ["sign", "verify"],
  ) as CryptoKeyPair;
  const exported = await crypto.subtle.exportKey(
    "pkcs8",
    pair.privateKey,
  ) as ArrayBuffer;
  const bytes = new Uint8Array(exported);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  const encoded = btoa(binary).match(/.{1,64}/g)!.join("\n");
  return JSON.stringify({
    project_id: "test-project",
    client_email: "sender@test-project.iam.gserviceaccount.com",
    private_key:
      `-----BEGIN PRIVATE KEY-----\n${encoded}\n-----END PRIVATE KEY-----\n`,
    token_uri: "https://oauth2.googleapis.com/token",
  });
}
