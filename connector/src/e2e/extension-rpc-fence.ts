// SPDX-License-Identifier: MIT
/** A matched extension RPC was refused before an uncertain transport outcome. */
export class ExtensionQuotaRefusal extends Error {
  constructor() { super('quota_exceeded'); }
}

/** A matched background read poll was temporarily refused on a usable socket.
 * Nothing was admitted; the reader keeps its work pending for a later tick. */
export class ExtensionReadRefusal extends Error {
  constructor() { super('temporarily_unavailable'); }
}

/** One socket owns the extension mutation lane across protocol revisions. */
export class ExtensionRpcFence {
  #tail = Promise.resolve();
  run<T>(work: () => Promise<T>): Promise<T> {
    const result = this.#tail.then(work);
    this.#tail = result.then(() => {}, () => {});
    return result;
  }
}
