// SPDX-License-Identifier: MIT
import { watch } from 'node:fs';

/** Observe durable fixture state, including atomic renames, without polling a
 * loaded host. Subscribe before checking so a transition cannot be missed. */
export async function fileCondition(directory: string, predicate: () => boolean): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const watcher = watch(directory, check);
    const timer = setTimeout(() => finish(Error('file_condition_hung')), 90_000);
    function finish(error?: unknown) {
      clearTimeout(timer); watcher.close();
      if (error) reject(error); else resolve();
    }
    function check() {
      try { if (predicate()) finish(); }
      catch (error) { finish(error); }
    }
    watcher.on('error', finish);
    check();
  });
}
