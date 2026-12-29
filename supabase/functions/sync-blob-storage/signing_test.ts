// SPDX-License-Identifier: MIT
import { S3Client } from "@aws-sdk/client-s3";
import { assert, assertEquals } from "@std/assert";
import { signUploadRequest, UPLOAD_SIGNED_HEADERS } from "./signing.ts";

Deno.test("presigned upload binds exact length and content type", async () => {
  const client = new S3Client({
    region: "auto",
    endpoint: "https://example.test",
    forcePathStyle: true,
    credentials: {
      accessKeyId: "test-access-key",
      secretAccessKey: "test-secret-key",
    },
  });

  const result = await signUploadRequest({
    client,
    bucket: "test-bucket",
    key: "user-id/attachment/file.bin",
    contentType: "application/octet-stream",
    contentLength: 1234,
    expiresIn: 900,
  });

  assertEquals(result.headers, {
    "content-length": "1234",
    "content-type": "application/octet-stream",
  });
  assertEquals(result.expiresIn, 900);
  const signedHeaders = new Set(
    new URL(result.url).searchParams.get("X-Amz-SignedHeaders")?.split(";") ??
      [],
  );
  for (const header of UPLOAD_SIGNED_HEADERS) {
    assert(signedHeaders.has(header), `${header} was not signed`);
  }
});

Deno.test("protected PUT signs the exact generation resource without new headers", async () => {
  const client = new S3Client({
    region: "auto",
    endpoint: "https://example.test",
    forcePathStyle: true,
    credentials: { accessKeyId: "fake", secretAccessKey: "fake" },
  });
  const paths: string[] = [];
  for (const generation of ["7", "8"]) {
    const key =
      `11111111-1111-4111-8111-111111111111/.sync-generation/${generation}/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/attachment/v3/file.bin`;
    const signed = await signUploadRequest({
      client,
      bucket: "bucket",
      key,
      contentType: "application/octet-stream",
      contentLength: 12,
      expiresIn: 900,
    });
    const url = new URL(signed.url);
    paths.push(decodeURIComponent(url.pathname));
    assertEquals(paths.at(-1), `/bucket/${key}`);
    assertEquals(signed.headers, {
      "content-length": "12",
      "content-type": "application/octet-stream",
    });
    for (const header of UPLOAD_SIGNED_HEADERS) {
      assert(
        url.searchParams.get("X-Amz-SignedHeaders")?.split(";").includes(
          header,
        ),
      );
    }
    assertEquals(url.searchParams.get("X-Amz-Expires"), "900");
  }
  assert(paths[0] !== paths[1]);
});
