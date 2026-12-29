// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import {
  DeleteObjectsCommand,
  ListObjectsV2Command,
  S3Client,
  S3ServiceException,
} from "@aws-sdk/client-s3";

function fixtureClient(xml: string, statusCode = 200) {
  return new S3Client({
    region: "auto",
    endpoint: "https://storage.fixture.invalid",
    credentials: { accessKeyId: "fixture", secretAccessKey: "fixture" },
    maxAttempts: 1,
    requestHandler: {
      handle: () =>
        Promise.resolve({
          response: {
            statusCode,
            headers: { "content-type": "application/xml" },
            body: new TextEncoder().encode(xml),
          },
        }),
    },
  });
}

Deno.test("S3 upgrade preserves list pagination and escaped private keys", async () => {
  const client = fixtureClient(`<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
<IsTruncated>true</IsTruncated><NextContinuationToken>page&amp;2</NextContinuationToken>
<Contents><Key>owner/a&amp;b.enc</Key><Size>21</Size></Contents>
</ListBucketResult>`);
  try {
    const response = await client.send(
      new ListObjectsV2Command({ Bucket: "fixture" }),
    );
    assertEquals(response.IsTruncated, true);
    assertEquals(response.NextContinuationToken, "page&2");
    assertEquals(response.Contents?.map(({ Key, Size }) => ({ Key, Size })), [
      { Key: "owner/a&b.enc", Size: 21 },
    ]);
  } finally {
    client.destroy();
  }
});

Deno.test("S3 upgrade keeps per-key failures in a successful multi-delete response", async () => {
  const client = fixtureClient(
    `<DeleteResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
<Deleted><Key>owner/removed.enc</Key></Deleted>
<Error><Key>owner/retained.enc</Key><Code>AccessDenied</Code><Message>denied</Message></Error>
</DeleteResult>`,
  );
  try {
    const response = await client.send(
      new DeleteObjectsCommand({
        Bucket: "fixture",
        Delete: {
          Objects: [{ Key: "owner/removed.enc" }, {
            Key: "owner/retained.enc",
          }],
        },
      }),
    );
    assertEquals(response.Deleted?.map(({ Key }) => Key), [
      "owner/removed.enc",
    ]);
    assertEquals(response.Errors?.map(({ Key, Code }) => ({ Key, Code })), [
      { Key: "owner/retained.enc", Code: "AccessDenied" },
    ]);
  } finally {
    client.destroy();
  }
});

Deno.test("S3 upgrade preserves an XML error as failure instead of an empty listing", async () => {
  const client = fixtureClient(
    "<Error><Code>AccessDenied</Code><Message>fixture denied</Message></Error>",
    403,
  );
  try {
    const error = await assertRejects(
      () => client.send(new ListObjectsV2Command({ Bucket: "fixture" })),
      S3ServiceException,
    );
    assertEquals(error.name, "AccessDenied");
    assertEquals(error.$metadata.httpStatusCode, 403);
  } finally {
    client.destroy();
  }
});
