// SPDX-License-Identifier: MIT
// Selection is independent of browser inputs so the planner can inspect it offline.
export function selectCases(cases, args) {
  const ids = cases.map(({ id }) => id);
  if (!ids.length || new Set(ids).size !== ids.length) throw new Error('Case inventory must be nonempty and unique');
  let requested;
  for (const arg of args) {
    if (arg === '--list-cases' || arg === '--source-red') continue;
    if (!arg.startsWith('--cases=') || requested) throw new Error(`Unknown or duplicate option: ${arg}`);
    requested = arg.slice('--cases='.length).split(',');
    if (requested.some(id => !ids.includes(id)) || new Set(requested).size !== requested.length) {
      throw new Error(`Unknown, empty or duplicate case selector: ${arg}`);
    }
  }
  return requested ? cases.filter(({ id }) => requested.includes(id)) : cases;
}
