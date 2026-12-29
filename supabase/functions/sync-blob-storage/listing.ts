// SPDX-License-Identifier: MIT
import type { ListKeysResult } from "./handler.ts";

export type ListPageResult = {
  Contents?: Array<{ Key?: string }>;
  IsTruncated?: boolean;
  NextContinuationToken?: string;
};

export type ListPage = (
  token: string | undefined,
  keysSoFar: number,
) => Promise<ListPageResult>;

// Drains an S3-compatible ListObjectsV2 pagination sequence via the injected
// listPage callback. Kept free of the S3 SDK and Deno env so it can be unit
// tested without network access or configuration.
export async function listAllKeys(
  listPage: ListPage,
  maxKeys: number,
  retainBatch = false,
): Promise<ListKeysResult> {
  const keys: string[] = [];
  let ContinuationToken: string | undefined;
  const continuationTokens = new Set<string>();
  let pageCount = 0;

  do {
    pageCount++;
    const response = await listPage(ContinuationToken, keys.length);

    for (const object of response.Contents ?? []) {
      if (object.Key) keys.push(object.Key);
      if (keys.length > maxKeys) {
        // Retirement can delete this bounded prefix and list again on the next
        // call. Ordinary callers still require a complete inventory.
        return {
          keys: retainBatch ? keys.slice(0, maxKeys) : [],
          truncated: true,
        };
      }
    }

    if (response.IsTruncated) {
      const nextToken = response.NextContinuationToken;
      if (typeof nextToken !== "string" || nextToken.length === 0) {
        // The provider claims more pages exist but did not hand us a way to
        // fetch them. Fail closed rather than reporting a partial listing
        // as complete: callers use this result for delete/wipe decisions.
        throw new Error("invalid S3 list continuation");
      }
      if (continuationTokens.has(nextToken) || pageCount > 16) {
        throw new Error("invalid S3 list continuation");
      }
      continuationTokens.add(nextToken);
      ContinuationToken = nextToken;
    } else {
      ContinuationToken = undefined;
    }
  } while (ContinuationToken);

  return { keys, truncated: false };
}
