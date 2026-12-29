// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrationUrls = [
  new URL(
    "../../migrations/20260722150000_free_tier_install_admission.sql",
    import.meta.url,
  ),
  new URL(
    "../../migrations/20260727143000_free_tier_admission_window.sql",
    import.meta.url,
  ),
];
const CLIENT = "a".repeat(64);

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
  `);
  for (const migrationUrl of migrationUrls) {
    await db.exec(await Deno.readTextFile(migrationUrl));
  }
  return db;
}

async function asService<T>(db: PGlite, sql: string): Promise<T> {
  await db.exec("SET ROLE service_role");
  try {
    const result = await db.query<{ result: T }>(sql);
    return result.rows[0].result;
  } finally {
    await db.exec("RESET ROLE");
  }
}

Deno.test("admission issuance is bounded and existing devices cannot be rotated", async () => {
  const db = await migratedDatabase();
  try {
    const devices = [
      "11111111-1111-4111-8111-111111111111",
      "22222222-2222-4222-8222-222222222222",
      "33333333-3333-4333-8333-333333333333",
      "44444444-4444-4444-8444-444444444444",
      "55555555-5555-4555-8555-555555555555",
      "66666666-6666-4666-8666-666666666666",
      "77777777-7777-4777-8777-777777777777",
    ];
    for (let index = 0; index < 5; index += 1) {
      const result = await asService<Record<string, unknown>>(
        db,
        `SELECT public.issue_free_tier_install_admission(
          '${devices[index]}', '${CLIENT}', '${String(index + 1).repeat(64)}'
        ) AS result`,
      );
      assertEquals(result.issued, true);
    }
    const denied = await asService<Record<string, unknown>>(
      db,
      `SELECT public.issue_free_tier_install_admission(
        '${devices[5]}', '${CLIENT}', '${"6".repeat(64)}'
      ) AS result`,
    );
    assertEquals(denied, { issued: false, code: "admission_limit" });

    // Rolling window: admissions older than 24h stop counting, so the same
    // client bucket self-heals without any manual repair.
    await db.exec(
      `UPDATE free_tier_install_admissions
       SET issued_at = issued_at - INTERVAL '25 hours'
       WHERE device_id IN ('${devices[1]}', '${devices[2]}')`,
    );
    const healed = await asService<Record<string, unknown>>(
      db,
      `SELECT public.issue_free_tier_install_admission(
        '${devices[6]}', '${CLIENT}', '${"7".repeat(64)}'
      ) AS result`,
    );
    assertEquals(healed.issued, true);

    const retry = await asService<Record<string, unknown>>(
      db,
      `SELECT public.issue_free_tier_install_admission(
        '${devices[0]}', '${CLIENT}', '${"1".repeat(64)}'
      ) AS result`,
    );
    assertEquals(retry, { issued: true, code: "retry" });

    const rotated = await asService<Record<string, unknown>>(
      db,
      `SELECT public.issue_free_tier_install_admission(
        '${devices[0]}', '${CLIENT}', '${"f".repeat(64)}'
      ) AS result`,
    );
    assertEquals(rotated, { issued: false, code: "already_issued" });
    const resolved = await asService<string>(
      db,
      `SELECT public.resolve_free_tier_install_admission(
        '${"1".repeat(64)}'
      ) AS result`,
    );
    assertEquals(resolved, devices[0]);
  } finally {
    await db.close();
  }
});

Deno.test("invalid capabilities fail closed and public roles cannot resolve", async () => {
  const db = await migratedDatabase();
  try {
    const invalid = await asService<string | null>(
      db,
      "SELECT public.resolve_free_tier_install_admission('invalid') AS result",
    );
    assertEquals(invalid, null);
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      try {
        await assertRejects(() =>
          db.exec(`SELECT public.resolve_free_tier_install_admission(
            '${"f".repeat(64)}'
          )`)
        );
      } finally {
        await db.exec("RESET ROLE");
      }
    }
  } finally {
    await db.close();
  }
});

Deno.test("pre-switch admissions resolve by stored hash after DB and HMAC material change", async () => {
  const { deriveAdmissionToken, hashAdmissionToken } = await import(
    "./admission.ts"
  );
  const device = "11111111-1111-4111-8111-111111111111";
  const nonce = "22222222-2222-4222-8222-222222222222";
  const oldToken = await deriveAdmissionToken(
    device,
    nonce,
    "synthetic-legacy-hash-salt",
  );
  const storedHash = await hashAdmissionToken(oldToken);
  // The documented seed also preserves issuance retries, not just validation.
  const dedicatedSecret = "synthetic-legacy-hash-salt";
  assertEquals(
    await deriveAdmissionToken(device, nonce, dedicatedSecret),
    oldToken,
  );
  const db = await migratedDatabase();
  try {
    const issued = await asService<{ issued: boolean }>(
      db,
      `SELECT public.issue_free_tier_install_admission('${device}', '${CLIENT}', '${storedHash}') AS result`,
    );
    assertEquals(issued.issued, true);
    // Even a later HMAC rotation cannot invalidate the already stored token.
    const newToken = await deriveAdmissionToken(
      device,
      nonce,
      "synthetic-rotated-hmac-material",
    );
    assertEquals(newToken === oldToken, false);
    assertEquals(
      await asService(
        db,
        `SELECT public.resolve_free_tier_install_admission('${await hashAdmissionToken(
          oldToken,
        )}') AS result`,
      ),
      device,
    );
    assertEquals(
      await asService(
        db,
        `SELECT public.resolve_free_tier_install_admission('${await hashAdmissionToken(
          newToken,
        )}') AS result`,
      ),
      null,
    );
    await db.exec(`UPDATE free_tier_install_admissions SET revoked_at = NOW()`);
    assertEquals(
      await asService(
        db,
        `SELECT public.resolve_free_tier_install_admission('${storedHash}') AS result`,
      ),
      null,
    );
  } finally {
    await db.close();
  }
});
