// SPDX-License-Identifier: MIT
export * from "./operation-health-protocol";

export function exactHealthSchema(
  sql: SqlStorage,
  expected: Readonly<Record<string, readonly string[]>>,
): boolean {
  const names = Object.keys(expected).sort();
  const tables = sql.exec<{ name: string }>(
    `SELECT name FROM sqlite_master
     WHERE type='table' AND name NOT GLOB 'sqlite_*'
       AND name NOT IN ('_cf_KV','_cf_METADATA')
     ORDER BY name LIMIT ?`,
    names.length + 1,
  ).toArray();
  if (
    tables.length !== names.length ||
    tables.some((row, index) => row.name !== names[index])
  ) return false;
  return names.every((table) => {
    const actual = sql.exec<{ name: string }>(`PRAGMA table_info(${table})`)
      .toArray().map((column) => column.name);
    const wanted = expected[table]!;
    return actual.length === wanted.length &&
      wanted.every((column) => actual.includes(column));
  });
}
