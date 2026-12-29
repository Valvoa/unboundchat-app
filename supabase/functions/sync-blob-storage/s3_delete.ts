// SPDX-License-Identifier: MIT
import {
  DeleteObjectsCommand,
  type DeleteObjectsCommandOutput,
} from "@aws-sdk/client-s3";
import { requireSuccessfulDeleteObjects } from "./handler.ts";

export function createS3DeleteKeys(
  bucket: string,
  send: (
    command: DeleteObjectsCommand,
    options: { abortSignal: AbortSignal },
  ) => Promise<DeleteObjectsCommandOutput>,
): (keys: string[]) => Promise<void> {
  return async (keys) => {
    for (let offset = 0; offset < keys.length; offset += 1000) {
      const batch = keys.slice(offset, offset + 1000);
      const result = await send(
        new DeleteObjectsCommand({
          Bucket: bucket,
          Delete: {
            Objects: batch.map((Key) => ({ Key })),
            Quiet: true,
          },
        }),
        { abortSignal: AbortSignal.timeout(30_000) },
      );
      requireSuccessfulDeleteObjects(result);
    }
  };
}
