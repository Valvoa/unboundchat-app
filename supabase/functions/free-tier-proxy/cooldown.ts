// SPDX-License-Identifier: MIT
/**
 * Per-device request cooldown with bounded memory.
 *
 * Entries are kept in ascending last-request order, so expired entries can be
 * dropped from the front on every write and a hard cap can evict the oldest
 * survivors. The tracker is per-isolate state, exactly as the plain map it
 * replaces was.
 */
export class CooldownTracker {
  readonly #lastRequestMs = new Map<string, number>();
  readonly #cooldownMs: number;
  readonly #maxEntries: number;

  constructor(cooldownMs: number, maxEntries: number) {
    this.#cooldownMs = cooldownMs;
    this.#maxEntries = Math.max(1, Math.floor(maxEntries));
  }

  get size(): number {
    return this.#lastRequestMs.size;
  }

  /** True when the key is outside its cooldown; records the request if so. */
  tryAcquire(
    deviceId: string,
    nowMs: number = Date.now(),
    purpose: "chat" | "naming" = "chat",
  ): boolean {
    return this.acquire(deviceId, nowMs, purpose) === 0;
  }

  /**
   * Records the request and returns 0 when the key is outside its cooldown.
   * Otherwise returns the wait left in the window (1..cooldownMs), so the
   * refusal can tell the client when to come back instead of letting it
   * retry into the same window. A refused attempt never extends the window.
   */
  acquire(
    deviceId: string,
    nowMs: number = Date.now(),
    purpose: "chat" | "naming" = "chat",
  ): number {
    // Title generation commonly follows a short chat response within five
    // seconds. Each purpose keeps its own cooldown inside the same memory cap.
    const key = `${purpose}:${deviceId}`;
    const last = this.#lastRequestMs.get(key);
    if (last !== undefined && nowMs - last < this.#cooldownMs) {
      // A clock step backwards still refuses, but never reports more than
      // one window.
      return Math.min(this.#cooldownMs, this.#cooldownMs - (nowMs - last));
    }
    // Re-insert so the iteration order stays oldest-first for eviction.
    this.#lastRequestMs.delete(key);
    this.#lastRequestMs.set(key, nowMs);
    this.#evict(nowMs);
    return 0;
  }

  #evict(nowMs: number): void {
    for (const [key, lastMs] of this.#lastRequestMs) {
      if (nowMs - lastMs < this.#cooldownMs) break;
      this.#lastRequestMs.delete(key);
    }
    while (this.#lastRequestMs.size > this.#maxEntries) {
      const oldest = this.#lastRequestMs.keys().next();
      if (oldest.done) break;
      this.#lastRequestMs.delete(oldest.value);
    }
  }
}
