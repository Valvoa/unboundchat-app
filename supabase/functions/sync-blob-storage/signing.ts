// SPDX-License-Identifier: MIT
import {
  PutObjectCommand,
  S3Client,
  type S3ClientConfig,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";

export function createBlobStorageClient(config: S3ClientConfig): S3Client {
  // A presigned PUT has no body yet. Optional SDK checksums would bind the
  // empty body instead of the ciphertext the client will upload later.
  return new S3Client({
    ...config,
    requestChecksumCalculation: "WHEN_REQUIRED",
  });
}

export const UPLOAD_SIGNED_HEADERS = new Set([
  "content-length",
  "content-type",
]);

export type SignedUpload = {
  url: string;
  headers: Readonly<Record<string, string>>;
  expiresIn: number;
};

export async function signUploadRequest(options: {
  client: S3Client;
  bucket: string;
  key: string;
  contentType: string;
  contentLength: number;
  expiresIn: number;
}): Promise<SignedUpload> {
  const headers = {
    "content-length": String(options.contentLength),
    "content-type": options.contentType,
  };
  const url = await getSignedUrl(
    options.client,
    new PutObjectCommand({
      Bucket: options.bucket,
      Key: options.key,
      ContentType: options.contentType,
      ContentLength: options.contentLength,
    }),
    {
      expiresIn: options.expiresIn,
      signableHeaders: UPLOAD_SIGNED_HEADERS,
    },
  );

  const signedHeaders = new Set(
    new URL(url).searchParams.get("X-Amz-SignedHeaders")?.split(";") ?? [],
  );
  for (const header of UPLOAD_SIGNED_HEADERS) {
    if (!signedHeaders.has(header)) {
      throw new Error(`presigned upload omitted required header: ${header}`);
    }
  }
  return { url, headers, expiresIn: options.expiresIn };
}
