// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const FILES = [
  "20261225095900_sync_blob_upload_size",
  "20261225100000_sync_storage_limits",
  "20261225100100_sync_attachment_bucket_policies",
];

async function run(db: PGlite, folder: string, names: string[], suffix = "") {
  for (const name of names) {
    await db.exec(
      await Deno.readTextFile(
        new URL(`../../${folder}/${name}${suffix}.sql`, import.meta.url),
      ),
    );
  }
}

const PLATFORM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;
  GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT ALL ON TABLES TO anon, authenticated, service_role;
  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
  CREATE SCHEMA auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA storage;
  CREATE SCHEMA graphql_public;
  GRANT USAGE ON SCHEMA auth, storage TO authenticated;
  CREATE TABLE auth.users (id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now());
  CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
  $$;
  CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '')
  $$;
  CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB,
      '{}'::JSONB)
  $$;
  CREATE TABLE storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    bucket_id TEXT, name TEXT, owner UUID,
    created_at TIMESTAMPTZ DEFAULT now());
  ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
  GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO authenticated;
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;

const BIG = 1e12;
type Usage = {
  counted_bytes: number;
  written_bytes: number;
  counted_files: number;
  written_files: number;
  counted: boolean;
};

class Account {
  readonly user = crypto.randomUUID();
  readonly phone = crypto.randomUUID();
  readonly laptop = crypto.randomUUID();

  constructor(private readonly db: PGlite) {}

  async act(session = this.phone, platform = "ios"): Promise<void> {
    await this.db.exec("RESET ROLE");
    await this.db.query(
      `SELECT set_config('request.jwt.claims', $1, FALSE),
        set_config('request.jwt.claim.sub', $2, FALSE),
        set_config('request.jwt.claim.role', 'authenticated', FALSE),
        set_config('request.headers', $3, FALSE)`,
      [
        JSON.stringify({
          sub: this.user,
          role: "authenticated",
          session_id: session,
          aal: "aal1",
        }),
        this.user,
        JSON.stringify({ "x-unbound-platform": platform }),
      ],
    );
    await this.db.exec("SET ROLE authenticated");
  }

  async create(): Promise<this> {
    await this.db.exec("RESET ROLE");
    await this.db.query("INSERT INTO auth.users(id) VALUES ($1)", [this.user]);
    await this.db.query(
      "INSERT INTO auth.sessions(id, user_id) VALUES ($1, $3), ($2, $3)",
      [this.phone, this.laptop, this.user],
    );
    await this.act();
    await this.db.query(
      `SELECT * FROM public.initialize_own_sync_encryption_v3($1, 0,
        'AAAAAAAAAAAAAAAAAAAAAA==', 'AAAAAAAAAAAAAAAAAAAAAA==',
        'AAAAAAAAAAAAAAAA')`,
      [this.user],
    );
    await this.conversation("c1");
    return this;
  }

  conversation(id: string) {
    return this.db.query(
      `INSERT INTO public.sync_conversations
        (user_id, sync_id, encrypted_data, nonce, revision, base_revision)
       VALUES ($1, $2, 'x', 'n', 1, -1)`,
      [this.user, id],
    );
  }

  messages(prefix: string, count: number, bytes = 10, conversation = "c1") {
    return this.db.query(
      `INSERT INTO public.sync_messages (user_id, conversation_sync_id, sync_id,
        encrypted_data, nonce, revision, base_revision)
       SELECT $1, $2, $3 || g, public.noise($5::int), 'n', 1, -1
       FROM generate_series(1, $4::int) AS g`,
      [this.user, conversation, prefix, count, bytes],
    );
  }

  // The upsert every released app sends for a deleted row: the ciphertext goes
  // up once more.
  deleteMessage(id: string, bytes: number) {
    return this.db.query(
      `INSERT INTO public.sync_messages (user_id, conversation_sync_id, sync_id,
        encrypted_data, nonce, revision, base_revision, is_deleted)
       SELECT user_id, conversation_sync_id, sync_id, public.noise($3::int), 'n',
        revision + 1, revision, TRUE
       FROM public.sync_messages WHERE user_id = $1 AND sync_id = $2
       ON CONFLICT (user_id, sync_id) DO UPDATE SET
         encrypted_data = EXCLUDED.encrypted_data, revision = EXCLUDED.revision,
         base_revision = EXCLUDED.base_revision, is_deleted = TRUE`,
      [this.user, id, bytes],
    );
  }

  async reserve(attachment: string, bytes: number): Promise<string> {
    const name = crypto.randomUUID();
    const key =
      `${this.user}/.sync-generation/0/${name}/${attachment}/v3/file.bin`;
    await this.db.query(
      "SELECT public.reserve_own_sync_blob_upload_sized($1, $2, 0, $3)",
      [key, `${this.user}/${attachment}/v3/file.bin`, bytes],
    );
    return key;
  }

  async usage(): Promise<Usage> {
    const [row] = await this.admin<Usage>(
      `SELECT counted_bytes::float8, written_bytes::float8,
        counted_files::float8, written_files::float8,
        counted_at IS NOT NULL AS counted
       FROM private.sync_storage_usage WHERE user_id = $1`,
    );
    return row;
  }

  // Runs one statement as the database owner; $1 is this account.
  async admin<T>(sql: string): Promise<T[]> {
    await this.db.exec("RESET ROLE");
    const { rows } = await this.db.query<T>(sql, [this.user]);
    await this.act();
    return rows;
  }

  // What the cron job runs, until no account is due. Tells whether this account
  // was among them.
  async recount(): Promise<boolean> {
    await this.db.exec("RESET ROLE");
    const owners: string[] = [];
    while (true) {
      const { rows } = await this.db.query<{ owner: string | null }>(
        "SELECT private.recount_sync_storage() AS owner",
      );
      if (rows[0].owner === null) break;
      owners.push(rows[0].owner);
    }
    await this.act();
    return owners.includes(this.user);
  }

  tenMinutesLater() {
    return this.admin(
      `UPDATE private.sync_storage_usage
       SET counted_at = counted_at - INTERVAL '11 minutes' WHERE user_id = $1`,
    );
  }
}

async function setLimits(db: PGlite, bytes = BIG, fileBytes = BIG) {
  await db.exec("RESET ROLE");
  await db.query(
    "UPDATE private.sync_storage_limits SET max_bytes = $1, max_file_bytes = $2",
    [bytes, fileBytes],
  );
}

async function refused(write: () => Promise<unknown>): Promise<void> {
  const error = await assertRejects(write, Error, "sync_storage_limit_reached");
  assertEquals((error as Error & { code?: string }).code, "42501");
}

Deno.test("Cloud Sync storage has one limit per account", async (t) => {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    // Text the database cannot compress, like real ciphertext.
    await db.exec(`CREATE FUNCTION public.noise(bytes INT) RETURNS TEXT
      LANGUAGE sql VOLATILE AS $$
        SELECT left(string_agg(md5(random()::text), ''), bytes)
        FROM generate_series(0, bytes / 32) $$`);

    await t.step("the shipped limits are finite and enforced", async () => {
      const { rows } = await db.query(
        `SELECT max_bytes::float8, max_file_bytes::float8, enforced
         FROM private.sync_storage_limits`,
      );
      assertEquals(rows, [{
        max_bytes: 1.5 * 1024 ** 3,
        max_file_bytes: 15e9,
        enforced: true,
      }]);
    });

    await t.step("the limit is the same whatever the client says", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 8, 10_000);
      for (const platform of ["ios", "macos"]) {
        await account.act(account.phone, platform);
        await refused(() => account.messages("over", 2, 10_000));
      }
      // Reading what is stored keeps working.
      const { rows } = await db.query(
        "SELECT sync_id FROM public.sync_messages WHERE user_id = $1",
        [account.user],
      );
      assertEquals(rows.length, 8);
    });

    await t.step("many small rows reach the limit too", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await refused(() => account.messages("tiny", 300, 1));
    });

    await t.step("a second device shares the same limit", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("phone", 5, 10_000);
      await account.act(account.laptop);
      await db.query("SELECT public.bootstrap_sync_ciphertext_session_v3()");
      await account.messages("laptop", 3, 10_000);
      await refused(() => account.messages("laptop-over", 2, 10_000));
      await account.act(account.phone);
      await refused(() => account.messages("phone-over", 2, 10_000));
    });

    await t.step("the profile row works on a full account", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 9, 10_000);
      await refused(() => account.messages("over", 1, 10_000));
      const before = await account.usage();
      const profile = (bytes: number) =>
        db.query(
          `UPDATE public.user_sync_profiles
           SET encrypted_system_prompts = public.noise($2),
             system_prompts_nonce = 'AAAAAAAAAAAAAAAA',
             system_prompts_revision = system_prompts_revision + 1
           WHERE id = $1`,
          [account.user, bytes],
        );
      await profile(1_100_000);
      // Wrong passphrases are counted and forgiven beside a large profile.
      const attempts = async () => {
        const [row] = await account.admin<{ n: number }>(
          `SELECT failed_decryption_attempts AS n
           FROM public.user_sync_profiles WHERE id = $1`,
        );
        return row.n;
      };
      await db.query(
        "SELECT public.increment_own_failed_decryption_attempts()",
      );
      assertEquals(await attempts(), 1);
      await db.query("SELECT public.reset_own_failed_decryption_attempts()");
      assertEquals(await attempts(), 0);
      assertEquals(await account.usage(), before);
      assert(await account.recount());
      assert((await account.usage()).counted_bytes < 100_000);
      // The row itself may not pass 16 MiB, however much room is left.
      await setLimits(db);
      await account.act();
      await profile(16_000_000);
      await refused(() => profile(17_000_000));
    });

    await t.step("a recount finds the space of removed rows", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 9, 10_000);
      await refused(() => account.messages("over", 1, 10_000));
      await account.admin(
        "DELETE FROM public.sync_messages WHERE user_id = $1 AND sync_id <> 'm1'",
      );
      await refused(() => account.messages("over", 1, 10_000));
      assert(await account.recount());
      const after = await account.usage();
      assertEquals([after.written_bytes, after.counted], [0, true]);
      assert(after.counted_bytes > 10_000 && after.counted_bytes < 13_000);
      await account.messages("again", 8, 10_000);
    });

    await t.step("edits count in full until the recount", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 1, 10_000);
      const edit = (revision: number) =>
        db.query(
          `UPDATE public.sync_messages SET encrypted_data = public.noise(10000),
            revision = $2, base_revision = $2 - 1 WHERE user_id = $1`,
          [account.user, revision],
        );
      for (let revision = 2; revision < 10; revision++) await edit(revision);
      await refused(() => edit(10));
      assert(await account.recount());
      await edit(10);
    });

    await t.step("a refusal never starts a recount", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 9, 10_000);
      const full = await account.usage();
      for (let i = 0; i < 5; i++) {
        await refused(() => account.messages("over", 1, 10_000));
      }
      assertEquals(await account.usage(), full);
      assertEquals(full.counted, false);
      // A full account is recounted once in ten minutes.
      assert(await account.recount());
      await refused(() => account.messages("over", 1, 10_000));
      assert(!(await account.recount()));
      await account.tenMinutesLater();
      assert(await account.recount());
      // One with plenty of room is not recounted at all.
      await setLimits(db);
      await account.tenMinutesLater();
      assert(!(await account.recount()));
    });

    await t.step("a small limit never locks an account out", async () => {
      await setLimits(db);
      const account = await new Account(db).create();
      const set = (change: string) =>
        account.admin(
          `UPDATE private.sync_storage_usage SET ${change} WHERE user_id = $1`,
        );
      // Files: erased, but 150 of 200 MB is below 80 percent.
      await set("limit_file_bytes = 200000000");
      for (const name of ["a1", "a2", "a3"]) {
        await account.reserve(name, 50_000_000);
      }
      await account.admin(
        `UPDATE public.sync_blob_upload_reservations
         SET claimed_at = now(), settled_at = now() WHERE user_id = $1`,
      );
      await refused(() => account.reserve("a4", 60_000_000));
      assert(await account.recount());
      await account.reserve("a4", 60_000_000);
      // With 100 MB left any single upload fits, so nothing is due.
      await set("counted_files = 0, written_files = 100000000");
      await account.tenMinutesLater();
      assert(!(await account.recount()));
      // Rows follow the same rule: 40 of 60 kB was used by rows now removed.
      await account.messages("m", 4, 10_000);
      await account.admin(
        "DELETE FROM public.sync_messages WHERE user_id = $1",
      );
      await set("limit_bytes = 60000");
      await refused(() => account.messages("over", 3, 10_000));
      assert(await account.recount());
      await account.messages("fits", 3, 10_000);
    });

    await t.step("deletes pass on a full account", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 9, 10_000);
      await refused(() => account.messages("over", 1, 10_000));
      for (let i = 1; i <= 8; i++) {
        await account.deleteMessage(`m${i}`, 10_050);
      }
      // Deleting the conversation marks the last message as well.
      await db.query(
        `UPDATE public.sync_conversations SET is_deleted = TRUE,
          revision = 2, base_revision = 1 WHERE user_id = $1`,
        [account.user],
      );
      const left = await account.admin(
        `SELECT 1 FROM public.sync_messages WHERE user_id = $1
          AND NOT is_deleted`,
      );
      assertEquals(left, []);
      await refused(() => account.conversation("c3"));
    });

    await t.step("deleted rows cannot hold unlimited data", async () => {
      await setLimits(db, 100_000);
      const account = await new Account(db).create();
      await account.messages("m", 5, 10);
      await account.deleteMessage("m1", 150_000);
      await refused(() => account.deleteMessage("m2", 150_000));
      assert(await account.recount());
      await refused(() => account.deleteMessage("m2", 150_000));
    });

    await t.step("a file address is refused over the limit", async () => {
      await setLimits(db, BIG, 1_000);
      const account = await new Account(db).create();
      await account.reserve("a1", 600);
      await refused(() => account.reserve("a2", 500));
      const kept = await account.admin(
        `SELECT size_bytes::float8 AS size
         FROM public.sync_blob_upload_reservations WHERE user_id = $1`,
      );
      assertEquals(kept, [{ size: 600 }]);
      // Claimed for deletion is still stored; settled is erased.
      const recounted = async (change: string) => {
        await account.admin(
          `UPDATE public.sync_blob_upload_reservations SET ${change}
           WHERE user_id = $1`,
        );
        await account.reserve("small", 300);
        await account.tenMinutesLater();
        await account.recount();
        return (await account.usage()).counted_files;
      };
      assertEquals(await recounted("claimed_at = now()"), 900);
      await refused(() => account.reserve("a2", 500));
      await setLimits(db, BIG, 1_300);
      await account.act();
      assertEquals(
        await recounted("claimed_at = now(), settled_at = now()"),
        300,
      );
      await account.reserve("a2", 900);
      for (const length of [-5, 69_905_104]) {
        await assertRejects(
          () => account.reserve("a5", length),
          Error,
          "sync_blob_length_invalid",
        );
      }
    });

    await t.step("failed uploads stop counting once erased", async () => {
      await setLimits(db, BIG, 200_000_000);
      const account = await new Account(db).create();
      const kept = await account.reserve("kept", 1_000_000);
      for (let i = 0; i < 3; i++) await account.reserve("a1", 60_000_000);
      await refused(() => account.reserve("a1", 60_000_000));
      await account.admin(
        `UPDATE public.sync_blob_upload_reservations SET published_at = now()
         WHERE user_id = $1 AND storage_key = '${kept}'`,
      );
      const later = (hours: number) =>
        account.admin(
          `WITH moved AS (UPDATE public.sync_blob_upload_reservations
             SET signed_until = signed_until - INTERVAL '${hours} hours',
               put_horizon = put_horizon - INTERVAL '${hours} hours'
             WHERE user_id = $1)
           UPDATE public.sync_blob_cleanup_jobs SET next_attempt = now()
           WHERE user_id = $1`,
        );
      // The real cleanup job, with the answer of the file store.
      const cleanUp = async (erased: boolean) => {
        await db.exec(`RESET ROLE; SELECT set_config(
          'request.jwt.claim.role', 'service_role', FALSE)`);
        const { rows } = await db.query<{ key: string }>(
          `SELECT storage_key AS key, public.record_sync_blob_cleanup_attempt(
            user_id, storage_key, lease, $1)
           FROM public.claim_sync_blob_cleanup_jobs() WHERE user_id = $2`,
          [erased, account.user],
        );
        assertEquals(rows.length, 3);
        assert(rows.every((row) => row.key !== kept));
        await account.act();
      };
      const counted = async () => {
        await account.tenMinutesLater();
        assert(await account.recount());
        return (await account.usage()).counted_files;
      };
      // Erased, but signed less than six hours ago: a day of failed uploads
      // stays within a few limits.
      await later(5);
      await cleanUp(true);
      assertEquals(await counted(), 181_000_000);
      // Older, but the store refused to erase: the files may still be there.
      await later(2);
      await cleanUp(false);
      assertEquals(await counted(), 181_000_000);
      await later(0);
      await cleanUp(true);
      assertEquals(await counted(), 1_000_000);
      await account.reserve("a1", 60_000_000);
    });

    await t.step("the older reservation call keeps working", async () => {
      await setLimits(db, BIG, 1_000);
      const account = await new Account(db).create();
      const name = crypto.randomUUID();
      await db.query(
        "SELECT public.reserve_own_sync_blob_upload($1, $2, 0)",
        [
          `${account.user}/.sync-generation/0/${name}/a1/v3/file.bin`,
          `${account.user}/a1/v3/file.bin`,
        ],
      );
      await account.reserve("a2", 900);
      await account.recount();
      assertEquals((await account.usage()).counted_files, 900);
    });

    await t.step("the older bucket stays readable and deletable", async () => {
      const account = await new Account(db).create();
      const name = `${account.user}/a1/v3/file.bin`;
      const upload = `INSERT INTO storage.objects (bucket_id, name)
        VALUES ('sync-attachments', $1 || '/a1/v3/file.bin')`;
      await assertRejects(
        () => db.query(upload, [account.user]),
        Error,
        "row-level security",
      );
      await account.admin(upload);
      for (const verb of ["SELECT name", "DELETE"]) {
        const { rows } = await db.query(
          `${verb} FROM storage.objects WHERE name = $1` +
            (verb === "DELETE" ? " RETURNING name" : ""),
          [name],
        );
        assertEquals(rows.length, 1);
      }
    });

    await t.step("one account can get its own limit", async () => {
      await setLimits(db, 50_000, 1_000);
      const account = await new Account(db).create();
      await refused(() => account.messages("over", 6, 10_000));
      await account.conversation("c2");
      await account.admin(
        `UPDATE private.sync_storage_usage SET limit_bytes = 100000,
          limit_file_bytes = 5000 WHERE user_id = $1`,
      );
      await account.messages("fits", 6, 10_000);
      await account.reserve("a1", 4_000);
      const other = await new Account(db).create();
      await refused(() => other.messages("over", 6, 10_000));
      await refused(() => other.reserve("a1", 4_000));
    });

    await t.step("counting can continue without refusing", async () => {
      await setLimits(db, 10_000);
      const account = await new Account(db).create();
      await refused(() => account.messages("over", 2, 10_000));
      await db.exec(
        "RESET ROLE; UPDATE private.sync_storage_limits SET enforced = FALSE",
      );
      await account.act();
      await account.messages("allowed", 2, 10_000);
      assert((await account.usage()).written_bytes > 20_000);
      await db.exec(
        "RESET ROLE; UPDATE private.sync_storage_limits SET enforced = TRUE",
      );
    });

    await t.step("deleting a full account removes its counter", async () => {
      await setLimits(db);
      const account = await new Account(db).create();
      await account.messages("m", 5, 1_000);
      await setLimits(db, 10, 10);
      await account.admin("DELETE FROM auth.sessions WHERE user_id = $1");
      await account.admin("DELETE FROM auth.users WHERE id = $1");
      assertEquals(await account.usage(), undefined);
      await setLimits(db);
    });

    await t.step("every client-writable sync table is guarded", async () => {
      await db.exec("RESET ROLE");
      const { rows } = await db.query<{ writable: string[] }>(
        `SELECT array_agg(DISTINCT tablename::text ORDER BY tablename::text)
          AS writable FROM pg_policies
         WHERE schemaname = 'public' AND permissive = 'PERMISSIVE'
          AND cmd IN ('INSERT', 'ALL')
          AND roles && ARRAY['authenticated', 'public']::name[]
          AND (tablename LIKE 'sync\\_%' OR tablename = 'user_sync_profiles')
          -- Written only by increment_sync_version, which caps and expires it.
          AND tablename <> 'sync_version_increment_ledger'`,
      );
      const guards = await db.query<{ name: string; tables: string[] }>(
        `SELECT tgname::text AS name,
          array_agg(tgrelid::regclass::text ORDER BY tgrelid::regclass::text)
          AS tables FROM pg_trigger WHERE tgname LIKE 'sync\\_storage\\_%'
         GROUP BY tgname ORDER BY tgname`,
      );
      // No guard on DELETE: removing rows never waits for the counter.
      assertEquals(guards.rows, [
        { name: "sync_storage_insert", tables: rows[0].writable },
        { name: "sync_storage_update", tables: rows[0].writable },
      ]);
    });

    await t.step("clients cannot read or change the counters", async () => {
      await new Account(db).create();
      for (
        const sql of [
          "SELECT * FROM private.sync_storage_usage",
          "UPDATE private.sync_storage_limits SET enforced = FALSE",
          "SELECT private.recount_sync_storage()",
          "SELECT private.add_sync_storage(auth.uid(), -1000000, 0, FALSE)",
        ]
      ) {
        await assertRejects(() => db.query(sql), Error, "permission denied");
      }
    });

    await t.step(
      "the migrations can be rolled back and applied again",
      async () => {
        await setLimits(db);
        const account = await new Account(db).create();
        await account.messages("m", 4, 100);
        await db.exec("RESET ROLE");
        await run(db, "rollbacks", FILES.toReversed(), ".rollback");
        const { rows } = await db.query(
          "SELECT 1 FROM pg_trigger WHERE tgname LIKE 'sync\\_storage\\_%'",
        );
        assertEquals(rows, []);
        await account.act();
        await account.messages("uncounted", 20, 5_000);
        await db.query(
          `INSERT INTO storage.objects (bucket_id, name)
         VALUES ('sync-attachments', $1 || '/a1/file.bin')`,
          [account.user],
        );
        await db.exec("RESET ROLE");
        await run(db, "migrations", FILES);
        // Older rows are not counted at once; the first recount finds them.
        await setLimits(db, 50_000);
        await account.act();
        await account.messages("again", 9, 5_000);
        assert(await account.recount());
        assert((await account.usage()).counted_bytes > 145_000);
        await refused(() => account.messages("over", 1));
      },
    );
  } finally {
    await db.close();
  }
});
