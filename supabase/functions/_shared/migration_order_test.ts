// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";

const migrationsUrl = new URL("../../migrations/", import.meta.url);

async function migrationFiles(): Promise<string[]> {
  const files: string[] = [];
  for await (const entry of Deno.readDir(migrationsUrl)) {
    if (entry.isFile && entry.name.endsWith(".sql")) files.push(entry.name);
  }
  return files.toSorted();
}

function versionOf(file: string): string {
  return file.split("_", 1)[0];
}

Deno.test("migration versions cannot mix daily and timestamp precision", async () => {
  const files = await migrationFiles();
  const dailyVersions = files
    .map(versionOf)
    .filter((version) => /^\d{8}$/.test(version));

  for (const dailyVersion of dailyVersions) {
    const conflicting = files.filter((file) =>
      /^\d{14}_/.test(file) && file.startsWith(dailyVersion)
    );
    assertEquals(
      conflicting,
      [],
      `${dailyVersion} mixes 8- and 14-digit versions, which changes ` +
        "local/remote migration ordering",
    );
  }
});

Deno.test("RevenueCat writer hardening precedes authority cutover", async () => {
  const files = await migrationFiles();
  const writer = files.find((file) =>
    file.endsWith("_revenuecat_writer_hardening.sql")
  );
  const cutover = files.find((file) =>
    file.endsWith("_revenuecat_authority_cutover.sql")
  );
  const catalogAlignment = files.find((file) =>
    file.endsWith("_revenuecat_product_catalog_alignment.sql")
  );

  assert(writer !== undefined);
  assert(catalogAlignment !== undefined);
  assert(cutover !== undefined);
  assert(
    versionOf(writer) < versionOf(catalogAlignment) &&
      versionOf(catalogAlignment) < versionOf(cutover),
    "RevenueCat authority requires writer hardening and live catalog alignment",
  );
});

Deno.test("account Cloud authority follows every already-applied production migration", async () => {
  const files = await migrationFiles();
  const authority = files.filter((file) =>
    file.endsWith("_cloud_account_authority.sql")
  );
  assertEquals(authority, ["20261101000000_cloud_account_authority.sql"]);
  for (
    const applied of [
      "20261030130000", "20261030142609", "20261031013501",
      "20261031094830", "20261031120000", "20261031124830", "20261031154309",
    ]
  ) {
    assert(versionOf(authority[0]) > applied);
  }
});
