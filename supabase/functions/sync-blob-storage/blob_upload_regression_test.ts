// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { createBlobStorageClient, signUploadRequest } from "./signing.ts";

// A checksum-validating PUT endpoint: it consumes actual nonempty bytes and
// rejects a capability that binds the SDK's checksum of the absent body.
function checksumValidatingPut(request: Request): Promise<Response> {
  return request.arrayBuffer().then((body) => {
    const bytes = new Uint8Array(body);
    let crc = 0xffffffff;
    for (const byte of bytes) {
      crc ^= byte;
      for (let bit = 0; bit < 8; bit++) {
        crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
      }
    }
    crc = (crc ^ 0xffffffff) >>> 0;
    const actual = btoa(
      String.fromCharCode(
        crc >>> 24,
        (crc >>> 16) & 255,
        (crc >>> 8) & 255,
        crc & 255,
      ),
    );
    const expected = new URL(request.url).searchParams.get(
      "x-amz-checksum-crc32",
    );
    return new Response(null, {
      status: expected && expected !== actual ? 400 : 200,
    });
  });
}

Deno.test("a44i9: generation-bound presigned PUT accepts nonempty ciphertext", async () => {
  const client = createBlobStorageClient({
    region: "auto",
    endpoint: "https://storage.test",
    forcePathStyle: true,
    credentials: { accessKeyId: "fixture", secretAccessKey: "fixture" },
  });
  try {
    const ciphertext = Uint8Array.from([13, 220, 57, 18, 255, 0, 69, 142]);
    for (const generation of ["7", "8"]) {
      const key =
        `owner/.sync-generation/${generation}/profile/attachment/v3/file.bin`;
      const signed = await signUploadRequest({
        client,
        bucket: "bucket",
        key,
        contentLength: ciphertext.length,
        contentType: "application/octet-stream",
        expiresIn: 60,
      });
      const response = await checksumValidatingPut(
        new Request(signed.url, {
          method: "PUT",
          headers: signed.headers,
          body: ciphertext,
        }),
      );
      assertEquals(
        response.status,
        200,
        "nonempty ciphertext failed checksum validation",
      );
      const url = new URL(signed.url);
      assertEquals(url.pathname, `/bucket/${key}`);
      assertEquals(signed.headers, {
        "content-length": "8",
        "content-type": "application/octet-stream",
      });
      const headers = url.searchParams.get("X-Amz-SignedHeaders")!.split(";");
      assert(headers.includes("content-length"));
      assert(headers.includes("content-type"));
      assertEquals(url.searchParams.get("x-amz-checksum-crc32"), null);
    }
  } finally {
    client.destroy();
  }
});
