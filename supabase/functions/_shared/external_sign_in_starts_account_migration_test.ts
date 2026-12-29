// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const NAME = "20261225140000_external_sign_in_starts_account";
const migration = new URL(`../../migrations/${NAME}.sql`, import.meta.url);
const rollback = new URL(
  `../../rollbacks/${NAME}.rollback.sql`,
  import.meta.url,
);

const PLATFORM = `
  CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
  CREATE ROLE authenticator; CREATE ROLE supabase_admin;
  CREATE SCHEMA auth; CREATE SCHEMA storage; CREATE SCHEMA graphql_public;
  CREATE TABLE auth.users (id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now());
  CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID $$;
  CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '') $$;
  CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB,
      '{}'::JSONB) $$;
  CREATE TABLE storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    bucket_id TEXT, name TEXT, owner UUID, created_at TIMESTAMPTZ DEFAULT now());
  ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;

type Account = { id: string; email: string };
type Queryable = Pick<PGlite, "query">;

/** An account with a password, one session and one unfinished address change. */
async function passwordAccount(db: PGlite, email: string): Promise<Account> {
  const id = crypto.randomUUID();
  await db.query(
    `INSERT INTO auth.users(id, email, encrypted_password, email_change,
       email_change_token_new) VALUES ($1, $2, 'hash', 'next@example.test', 't')`,
    [id, email],
  );
  await attach(db, { id, email }, "email");
  await openSession(db, id);
  await db.query("INSERT INTO auth.one_time_tokens(user_id) VALUES ($1)", [id]);
  await db.query("INSERT INTO auth.flow_state(user_id) VALUES ($1), (NULL)", [
    id,
  ]);
  await db.query("INSERT INTO auth.mfa_factors(user_id) VALUES ($1)", [id]);
  return { id, email };
}

async function openSession(db: Queryable, id: string, owner = "user_id") {
  await db.query(`INSERT INTO auth.sessions(id, ${owner}) VALUES ($1, $2)`, [
    crypto.randomUUID(),
    id,
  ]);
}

/** A browser sign-in begins without an account and gets one with its code. */
async function issueCode(db: Queryable, id: string, owner = "user_id") {
  const flow = crypto.randomUUID();
  await db.query("INSERT INTO auth.flow_state(id) VALUES ($1)", [flow]);
  await db.query(`UPDATE auth.flow_state SET ${owner} = $2 WHERE id = $1`, [
    flow,
    id,
  ]);
  return flow;
}

/** Auth opens the session first and uses the code up in the same transaction. */
async function useCode(
  db: PGlite,
  id: string,
  flow: string,
  owner = "user_id",
) {
  await db.transaction(async (tx) => {
    await openSession(tx, id, owner);
    await tx.query("DELETE FROM auth.flow_state WHERE id = $1", [flow]);
  });
}

/** Signing in again updates the attached row. */
const signIn = (db: Queryable, id: string) =>
  db.query("UPDATE auth.identities SET id = id WHERE user_id = $1", [id]);

async function attach(
  db: Queryable,
  account: Account,
  provider: string,
  verified: boolean | null = true,
  email = account.email,
) {
  await db.query(
    `INSERT INTO auth.identities(user_id, provider, provider_id, identity_data)
     VALUES ($1, $2, $3, $4)`,
    [
      account.id,
      provider,
      crypto.randomUUID(),
      JSON.stringify(
        verified === null ? { email } : { email, email_verified: verified },
      ),
    ],
  );
}

async function state(db: PGlite, id: string) {
  const { rows } = await db.query<Record<string, unknown>>(
    `SELECT encrypted_password AS password, email_change AS pending,
       email_change_token_new AS pending_token,
       (SELECT count(*)::int FROM auth.sessions WHERE user_id = u.id) AS sessions,
       (SELECT count(*)::int FROM auth.one_time_tokens WHERE user_id = u.id) AS tokens,
       (SELECT count(*)::int FROM auth.flow_state WHERE user_id = u.id) AS flows,
       (SELECT count(*)::int FROM auth.mfa_factors WHERE user_id = u.id) AS factors,
       (SELECT string_agg(provider, ',' ORDER BY provider) FROM auth.identities
         WHERE user_id = u.id) AS providers
     FROM auth.users u WHERE id = $1`,
    [id],
  );
  return rows[0];
}

/** Rows as they were recorded before this rule existed. */
async function withoutRule(db: PGlite, record: () => Promise<void>) {
  const name = "start_account_from_external_sign_in";
  await db.exec(`ALTER TABLE auth.identities DISABLE TRIGGER ${name}`);
  await record();
  await db.exec(`ALTER TABLE auth.identities ENABLE TRIGGER ${name}`);
}

const endFirstMinute = (db: PGlite) =>
  db.exec(
    "UPDATE private.account_starts SET started_at = started_at - interval '61 seconds'",
  );

const kept = (providers: string) => ({
  password: "hash",
  pending: "next@example.test",
  pending_token: "t",
  sessions: 1,
  tokens: 1,
  flows: 1,
  factors: 1,
  providers,
});
const started = (providers: string) => ({
  password: null,
  pending: "",
  pending_token: "",
  sessions: 0,
  tokens: 0,
  flows: 0,
  factors: 0,
  providers,
});

Deno.test("external sign-in starts the account it is first attached to", async (t) => {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);

    await t.step("Google attached to a password account", async () => {
      const account = await passwordAccount(db, "google@example.test");
      const other = await passwordAccount(db, "not-google@example.test");
      await attach(db, account, "google");
      assertEquals(await state(db, account.id), started("email,google"));
      assertEquals(await state(db, other.id), kept("email"));
    });

    await t.step("Apple opens its own account and joins no other", async () => {
      const account = await passwordAccount(db, "apple@example.test");
      const refused = () =>
        assertRejects(
          () => attach(db, account, "apple"),
          Error,
          "external_sign_in_address_not_accepted",
        );
      await refused();
      assertEquals(await state(db, account.id), kept("email"));
      await attach(db, account, "google");
      await refused();
      assertEquals(await state(db, account.id), started("email,google"));

      // One attached earlier stays and signs in again by updating its row.
      const earlier = await passwordAccount(db, "earlier@example.test");
      await withoutRule(db, () => attach(db, earlier, "apple"));
      await db.query(
        "UPDATE auth.identities SET identity_data = identity_data WHERE user_id = $1",
        [earlier.id],
      );
      await openSession(db, earlier.id);
      assertEquals(await state(db, earlier.id), {
        ...kept("apple,email"),
        sessions: 2,
      });
      // The first Google sign-in with that address starts the account.
      await attach(db, earlier, "google");
      assertEquals(await state(db, earlier.id), started("email,google"));
    });

    await t.step("an account opened by Apple starts with Google", async () => {
      const account = { id: crypto.randomUUID(), email: "first@example.test" };
      await db.query("INSERT INTO auth.users(id, email) VALUES ($1, $2)", [
        account.id,
        account.email,
      ]);
      await attach(db, account, "apple");
      await openSession(db, account.id);
      assertEquals((await state(db, account.id)).providers, "apple");
      await attach(db, account, "google");
      const after = await state(db, account.id);
      assertEquals([after.sessions, after.providers], [0, "google"]);
    });

    await t.step("an attached sign-in may change its address", async () => {
      const account = await passwordAccount(db, "moved@example.test");
      await attach(db, account, "google");
      await db.query(
        `UPDATE auth.identities SET identity_data =
           '{"email":"new-address@example.test","email_verified":true}'
         WHERE user_id = $1 AND provider = 'google'`,
        [account.id],
      );
      await endFirstMinute(db);
      await openSession(db, account.id);
      const after = await state(db, account.id);
      assertEquals([after.sessions, after.providers], [1, "email,google"]);
    });

    await t.step("the browser sign-in in progress is kept", async () => {
      const { rows } = await db.query<{ n: number }>(
        "SELECT count(*)::int AS n FROM auth.flow_state WHERE user_id IS NULL",
      );
      assertEquals(rows[0].n, 5);
    });

    await t.step("a new account is created normally", async () => {
      const account = { id: crypto.randomUUID(), email: "new@example.test" };
      for (const verified of [true, false, null]) {
        account.id = crypto.randomUUID();
        await db.query("INSERT INTO auth.users(id, email) VALUES ($1, $2)", [
          account.id,
          account.email,
        ]);
        const provider = verified ? "apple" : "google";
        await attach(db, account, provider, verified);
        assertEquals((await state(db, account.id)).providers, provider);
      }
    });

    await t.step("a password set after the start stays", async () => {
      const account = await passwordAccount(db, "both@example.test");
      await attach(db, account, "google");
      await endFirstMinute(db);
      await db.query(
        "UPDATE auth.users SET encrypted_password = 'second' WHERE id = $1",
        [account.id],
      );
      await openSession(db, account.id);
      await attach(db, account, "google");
      const after = await state(db, account.id);
      assertEquals([after.password, after.sessions, after.providers], [
        "second",
        1,
        "email,google,google",
      ]);
    });

    await t.step("only the account's own address joins it", async () => {
      const id = crypto.randomUUID();
      for (const email of [`${id}@anon.unboundchat.app`, "own@example.test"]) {
        const account = await passwordAccount(db, email);
        for (const provider of ["google", "apple"]) {
          await assertRejects(
            () => attach(db, account, provider, true, "else@example.test"),
            Error,
            "external_sign_in_address_not_accepted",
          );
        }
        assertEquals(await state(db, account.id), kept("email"));
      }
    });

    await t.step("sign-ins attached earlier are retired", async () => {
      const account = await passwordAccount(db, "address@example.test");
      await withoutRule(db, async () => {
        await attach(db, account, "google", true, "else@example.test");
        await attach(db, account, "github", false);
        await db.query(
          "UPDATE auth.users SET phone = '100', phone_change = '200' WHERE id = $1",
          [account.id],
        );
      });
      await attach(db, account, "google");
      assertEquals(await state(db, account.id), started("email,google"));
      const { rows } = await db.query(
        "SELECT phone, phone_change FROM auth.users WHERE id = $1",
        [account.id],
      );
      assertEquals(rows, [{ phone: null, phone_change: "" }]);
    });

    await t.step("the first minute takes no earlier request", async () => {
      const account = await passwordAccount(db, "minute@example.test");
      await attach(db, account, "google");
      const late = [
        "UPDATE auth.users SET encrypted_password = 'late' WHERE id = $1",
        "UPDATE auth.users SET email = 'late@example.test' WHERE id = $1",
        "UPDATE auth.users SET email_change = 'late@example.test' WHERE id = $1",
        "UPDATE auth.users SET phone = '300' WHERE id = $1",
        "UPDATE auth.users SET phone_change = '300' WHERE id = $1",
      ];
      for (const statement of late) {
        await assertRejects(
          () => db.query(statement, [account.id]),
          Error,
          "account_just_started",
        );
      }
      assertEquals(await state(db, account.id), started("email,google"));

      // Clearing a value and what Auth keeps about the person are not held back.
      await db.query(
        `UPDATE auth.users SET encrypted_password = NULL, phone = NULL,
           raw_user_meta_data = '{}' WHERE id = $1`,
        [account.id],
      );

      await endFirstMinute(db);
      for (const statement of late) await db.query(statement, [account.id]);

      // A later start removes rows that no longer mean anything.
      await attach(
        db,
        await passwordAccount(db, "next@example.test"),
        "google",
      );
      const { rows } = await db.query<{ n: number }>(
        "SELECT count(*)::int AS n FROM private.account_starts",
      );
      assertEquals(rows[0].n, 1);
    });

    await t.step(
      "the first minute serves only the attached sign-in",
      async () => {
        const account = await passwordAccount(db, "session@example.test");
        await attach(db, account, "google");
        const refused = () =>
          assertRejects(
            () => openSession(db, account.id),
            Error,
            "account_just_started",
          );
        await refused();
        // A reset e-mail has a code of its own from the start.
        await db.query("INSERT INTO auth.flow_state(user_id) VALUES ($1)", [
          account.id,
        ]);
        await refused();
        // Auth signs in and opens the session in one transaction.
        await db.transaction(async (tx) => {
          await signIn(tx, account.id);
          await openSession(tx, account.id);
        });
        // In a browser it signs in and issues a code; the session comes later.
        await refused();
        const flow = await db.transaction(async (tx) => {
          await signIn(tx, account.id);
          return await issueCode(tx, account.id);
        });
        await useCode(db, account.id, flow);
        assertEquals((await state(db, account.id)).sessions, 2);
        // A code that is no longer there was used up by nobody.
        await assertRejects(
          () => useCode(db, account.id, flow),
          Error,
          "account_just_started",
        );

        await db.exec("DELETE FROM auth.flow_state WHERE user_id IS NOT NULL");
        await endFirstMinute(db);
        await openSession(db, account.id);
        assertEquals((await state(db, account.id)).sessions, 3);
      },
    );

    await t.step("a code issued beside the start is not kept", async () => {
      // An earlier browser sign-in was found before the start and goes on after.
      const account = await passwordAccount(db, "code@example.test");
      await withoutRule(
        db,
        () => attach(db, account, "google", true, "else@example.test"),
      );
      await attach(db, account, "google");
      await assertRejects(
        () => issueCode(db, account.id),
        Error,
        "account_just_started",
      );
      await endFirstMinute(db);
      assertEquals(await state(db, account.id), started("email,google"));
      await issueCode(db, account.id);
      assertEquals((await state(db, account.id)).flows, 1);
    });

    await t.step("a code that waits serves only its own sign-in", async () => {
      const account = await passwordAccount(db, "waiting@example.test");
      await withoutRule(
        db,
        () => attach(db, account, "google", true, "else@example.test"),
      );
      const earlier = await issueCode(db, account.id);
      // The first Google sign-in, in a browser: its code is not used yet.
      const flow = await db.transaction(async (tx) => {
        await attach(tx, account, "google");
        return await issueCode(tx, account.id);
      });
      const late = [
        () => openSession(db, account.id),
        () => issueCode(db, account.id),
        () => useCode(db, account.id, earlier),
      ];
      for (const request of late) {
        await assertRejects(request, Error, "account_just_started");
      }
      // Another browser signs in before the first one uses its code.
      const second = await db.transaction(async (tx) => {
        await signIn(tx, account.id);
        return await issueCode(tx, account.id);
      });
      await useCode(db, account.id, flow);
      await useCode(db, account.id, second);
      const { sessions, flows } = await state(db, account.id);
      assertEquals([sessions, flows], [2, 0]);
      // Neither code is remembered for a later request.
      await assertRejects(late[0], Error, "account_just_started");
    });

    await t.step("sign-ins that are off by default are retired", async () => {
      const tables = [
        "webauthn_credentials",
        "oauth_authorizations",
        "oauth_consents",
      ];
      const account = await passwordAccount(db, "optional@example.test");
      const other = await passwordAccount(db, "not-optional@example.test");
      for (const table of tables) {
        await db.exec(`CREATE TABLE auth.${table}(user_id uuid)`);
        await db.query(`INSERT INTO auth.${table} VALUES ($1), ($2), (NULL)`, [
          account.id,
          other.id,
        ]);
      }
      await attach(db, account, "google");
      for (const table of tables) {
        const { rows } = await db.query(
          `SELECT user_id FROM auth.${table} ORDER BY user_id`,
        );
        assertEquals(rows, [{ user_id: other.id }, { user_id: null }]);
        await db.exec(`DROP TABLE auth.${table}`);
      }
    });

    await t.step("a renamed column does not stop a sign-in", async () => {
      const both = await passwordAccount(db, "renamed@example.test");
      await withoutRule(db, () => attach(db, both, "google"));
      // The key and the metadata are what the statements below write themselves.
      const { rows } = await db.query<{ name: string }>(
        `SELECT format('%s RENAME %I', attrelid::regclass, attname) AS name
           FROM pg_attribute WHERE attnum > 0 AND NOT attisdropped
            AND attgenerated = '' AND attname NOT IN ('id', 'raw_user_meta_data')
            AND attrelid IN ('auth.users'::regclass, 'auth.identities'::regclass,
              'auth.sessions'::regclass, 'auth.flow_state'::regclass,
              'auth.mfa_factors'::regclass, 'auth.one_time_tokens'::regclass)
            `,
      );
      const names = rows.map((row) => row.name);
      for (const table of ["flow_state", "identities", "sessions"]) {
        assertEquals(names.includes(`auth.${table} RENAME user_id`), true);
      }
      const { rows: [identity] } = await db.query<{ id: string }>(
        "SELECT id FROM auth.identities WHERE user_id = $1 AND provider = 'google'",
        [both.id],
      );
      for (const name of names) {
        await db.exec(`BEGIN; ALTER TABLE ${name} TO renamed`);
        // What Auth writes when a person signs in again: no password, address
        // or phone changes, and the attached row is updated, not inserted.
        await db.query(
          "UPDATE auth.users SET raw_user_meta_data = '{}' WHERE id = $1",
          [both.id],
        );
        await db.query("UPDATE auth.identities SET id = id WHERE id = $1", [
          identity.id,
        ]);
        const owner = (table: string) =>
          name === `auth.${table} RENAME user_id` ? "renamed" : "user_id";
        const flow = await issueCode(db, both.id, owner("flow_state"));
        await openSession(db, both.id, owner("sessions"));
        await db.query("DELETE FROM auth.flow_state WHERE id = $1", [flow]);
        await db.exec("SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK");
      }
      assertEquals(await state(db, both.id), kept("email,google"));
    });

    await t.step("a check that cannot run issues no session", async () => {
      const recent = await passwordAccount(db, "recent@example.test");
      await attach(db, recent, "google");
      const first = await passwordAccount(db, "whole@example.test");
      for (
        const [table, reason] of [
          ["flow_state", "account_just_started"],
          ["identities", "user_id does not exist"],
        ]
      ) {
        const rename = (from: string, to: string) =>
          db.exec(`ALTER TABLE auth.${table} RENAME ${from} TO ${to}`);
        await rename("user_id", "renamed");
        // In the first minute the session is refused, not let through.
        await assertRejects(
          () => openSession(db, recent.id),
          Error,
          reason,
        );
        // At any other time the check is not reached.
        await db.exec("BEGIN");
        await endFirstMinute(db);
        await openSession(db, recent.id);
        await db.exec("SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK");
        await rename("renamed", "user_id");
      }
      // Without its owner column a table is not checked, but then no account
      // starts either: the sign-in is refused whole and nothing is retired.
      for (const table of ["flow_state", "sessions"]) {
        await db.exec(
          `BEGIN; ALTER TABLE auth.${table} RENAME user_id TO renamed`,
        );
        if (table === "sessions") await openSession(db, recent.id, "renamed");
        else await issueCode(db, recent.id, "renamed");
        await db.exec("SET CONSTRAINTS ALL IMMEDIATE");
        await assertRejects(
          () => attach(db, first, "google"),
          Error,
          "user_id",
        );
        await db.exec("ROLLBACK");
      }
      assertEquals(await state(db, first.id), kept("email"));
      assertEquals(await state(db, recent.id), started("email,google"));
    });

    await t.step("an unverified address cannot join an account", async () => {
      const account = await passwordAccount(db, "unverified@example.test");
      for (const verified of [false, null]) {
        await assertRejects(
          () => attach(db, account, "google", verified),
          Error,
          "external_sign_in_address_not_accepted",
        );
      }
      assertEquals(await state(db, account.id), kept("email"));
    });

    await t.step("an earlier unverified sign-in is detached", async () => {
      const account = { id: crypto.randomUUID(), email: "late@example.test" };
      await db.query("INSERT INTO auth.users(id, email) VALUES ($1, $2)", [
        account.id,
        account.email,
      ]);
      await attach(db, account, "google", false);
      await openSession(db, account.id);
      await attach(db, account, "google");
      const after = await state(db, account.id);
      assertEquals([after.sessions, after.providers], [0, "google"]);
    });

    await t.step("applying it changes no existing account", async () => {
      const both = await passwordAccount(db, "existing@example.test");
      await db.exec(await Deno.readTextFile(rollback));
      await attach(db, both, "google");
      assertEquals(await state(db, both.id), kept("email,google"));
      await db.exec(await Deno.readTextFile(migration));
      assertEquals(await state(db, both.id), kept("email,google"));
      // A repeated sign-in updates the attached row and leaves the rest alone.
      await db.query(
        "UPDATE auth.identities SET identity_data = identity_data WHERE user_id = $1",
        [both.id],
      );
      assertEquals(await state(db, both.id), kept("email,google"));
    });

    await t.step(
      "clients cannot reach the functions or the table",
      async () => {
        const { rows } = await db.query<{ allowed: boolean }>(
          `SELECT bool_or(has_function_privilege(r, f, 'EXECUTE')
             OR has_table_privilege(r, 'private.account_starts', 'SELECT')) AS allowed
         FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) AS r,
           unnest(ARRAY['private.start_account_from_external_sign_in()',
             'private.keep_started_account()',
             'private.require_attached_sign_in()',
             'private.note_used_code()']) AS f`,
        );
        assertEquals(rows[0].allowed, false);
      },
    );
  } finally {
    await db.close();
  }
});
