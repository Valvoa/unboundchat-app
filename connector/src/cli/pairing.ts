// SPDX-License-Identifier: MIT
/** Pairing is owned by the running E2E service, over its private console socket. */
export interface PairingProvider {
  payload(dataDir: string): Promise<Readonly<Record<string, string | number>>>;
  finish?(dataDir: string, confirm: (question: string) => Promise<boolean>, signal?: AbortSignal): Promise<void>;
}
