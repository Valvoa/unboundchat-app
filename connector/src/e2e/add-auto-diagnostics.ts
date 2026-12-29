// SPDX-License-Identifier: MIT
/** Closed operational event grammar. Only code/count enter connector exports;
 * names, identifiers, hashes and exception prose have no logging field. */
export function isAddAutoEventCode(code: string): boolean {
  return /^add_auto\.(negotiate|publish|ticket|chain|proof|authorize|plan|commit|read|notice|cancel|cleanup|install)\.(started|progress|ok|degraded|blocked|cancelled|timedOut|failed)$/.test(code);
}
