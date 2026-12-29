// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const owner = "11111111-1111-4111-8111-111111111111";
const other = "22222222-2222-4222-8222-222222222222";
const sid = (n: number) =>
  `33333333-3333-4333-8333-${String(n).padStart(12, "0")}`;
async function database({ install = true } = {}) {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
    CREATE ROLE authenticator;
    CREATE SCHEMA auth;
    CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql AS
      $$ SELECT current_setting('request.jwt.claims', true)::jsonb $$;
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS
      $$ SELECT (auth.jwt()->>'sub')::uuid $$;
    CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql AS
      $$ SELECT auth.jwt()->>'role' $$;
    CREATE TABLE auth.users(id uuid PRIMARY KEY);
    CREATE TABLE auth.sessions(id uuid PRIMARY KEY, user_id uuid REFERENCES auth.users,
      created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now(),
      not_after timestamptz, user_agent text);
    CREATE TABLE auth.refresh_tokens(session_id uuid REFERENCES auth.sessions ON DELETE CASCADE);
    CREATE TABLE public.user_devices(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES auth.users, device_id text, device_name text, platform text,
      is_active boolean, last_active_at timestamptz, first_registered_at timestamptz DEFAULT now(),
      UNIQUE(user_id, device_id));
    ALTER TABLE public.user_devices ENABLE ROW LEVEL SECURITY;
    CREATE POLICY own_devices ON public.user_devices TO authenticated USING (user_id = auth.uid());
    CREATE SCHEMA storage;
    CREATE TABLE storage.objects(id uuid);
    ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
    CREATE TABLE storage.migrations(id int);
    ALTER TABLE storage.migrations ENABLE ROW LEVEL SECURITY;
    CREATE TABLE public.sync_probe(user_id uuid, secret text);
    ALTER TABLE public.sync_probe ENABLE ROW LEVEL SECURITY;
    CREATE POLICY own_probe ON public.sync_probe TO authenticated USING (user_id = auth.uid());
    GRANT USAGE ON SCHEMA auth TO authenticated;
    GRANT SELECT,INSERT,UPDATE,DELETE ON public.user_devices,public.sync_probe TO authenticated;
    INSERT INTO auth.users VALUES ('${owner}'),('${other}');
    INSERT INTO auth.sessions(id,user_id,user_agent) VALUES
      ('${sid(1)}','${owner}','Android'),('${sid(2)}','${owner}','Windows'),
      ('${sid(3)}','${other}','Android'),('${sid(4)}','${owner}','Linux');
    INSERT INTO auth.refresh_tokens VALUES ('${sid(2)}');
    INSERT INTO public.sync_probe VALUES ('${owner}','ciphertext');
  `);
  if (!install) return db;
  await db.exec(
    await Deno.readTextFile(
      new URL(
        "../../migrations/20260929120000_device_session_management.sql",
        import.meta.url,
      ),
    ),
  );
  await login(db, owner, sid(1));
  await db.query(
    "SELECT public.register_own_device_session('phone','Samsung S24','android')",
  );
  await login(db, owner, sid(2));
  await db.query(
    "SELECT public.register_own_device_session('desktop','Studio','windows')",
  );
  await login(db, owner, sid(1));
  return db;
}
async function login(db: PGlite, user: string, session: string) {
  await db.query("SELECT set_config('request.jwt.claims',$1,false)", [
    JSON.stringify({ sub: user, session_id: session, role: "authenticated" }),
  ]);
}
async function value(db: PGlite, sql: string, args: unknown[] = []) {
  return (await db.query<{ v: unknown }>(sql, args)).rows[0].v;
}
Deno.test("devices include all own live sessions, including old unbound clients", async () => {
  const db = await database();
  try {
    const rows =
      (await db.query<{ device_id: string; is_current_device: boolean }>(
        "SELECT * FROM public.list_own_signed_in_devices()",
      )).rows;
    assertEquals(rows.length, 3);
    assertEquals(rows[0].device_id, "phone");
    assertEquals(rows[0].is_current_device, true);
    assertEquals(rows.some((r) => r.device_id === `session:${sid(4)}`), true);
  } finally {
    await db.close();
  }
});
Deno.test("sign-out removes only the owned target and denies its unexpired JWT", async () => {
  const db = await database();
  try {
    assertEquals(
      await value(db, "SELECT public.sign_out_own_device('desktop') v"),
      true,
    );
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM auth.sessions"),
      3,
    );
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM auth.refresh_tokens"),
      0,
    );
    assertEquals(
      await value(db, "SELECT public.sign_out_own_device('desktop') v"),
      true,
    );
    await login(db, owner, sid(2));
    assertEquals(
      await value(db, "SELECT public.is_own_auth_session_live() v"),
      false,
    );
    await assertRejects(
      () => db.query("SELECT public.require_live_auth_session()"),
      Error,
      "device_session_revoked",
    );
    await assertRejects(
      () =>
        db.query(
          "SELECT public.register_own_device_session('desktop','Studio','windows')",
        ),
      Error,
      "device_session_revoked",
    );
    await db.exec("SET ROLE authenticated");
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM public.sync_probe"),
      0,
    );
  } finally {
    await db.close();
  }
});
Deno.test("foreign targets, spoofed session owner and self sign-out are denied", async () => {
  const db = await database();
  try {
    assertEquals(
      await value(db, "SELECT public.sign_out_own_device($1) v", [
        `session:${sid(3)}`,
      ]),
      false,
    );
    await assertRejects(
      () => db.query("SELECT public.sign_out_own_device('phone')"),
      Error,
      "this device",
    );
    await login(db, other, sid(1));
    assertEquals(
      await value(db, "SELECT public.is_own_auth_session_live() v"),
      false,
    );
    await assertRejects(
      () => db.query("SELECT public.list_own_signed_in_devices()"),
      Error,
      "device_session_revoked",
    );
    await login(db, owner, sid(1));
    await db.query(
      "SELECT public.register_own_device_session('repaired','X','linux')",
    );
    await db.exec("SET ROLE authenticated");
    await assertRejects(
      () => db.query("UPDATE public.user_devices SET auth_session_ids = '{}'"),
      Error,
      "permission denied",
    );
  } finally {
    await db.close();
  }
});
Deno.test("legacy session sign-out, distinct sessions, audit and account-wide rate limit", async () => {
  const db = await database();
  try {
    assertEquals(
      await value(db, "SELECT public.sign_out_own_device($1) v", [
        `session:${sid(4)}`,
      ]),
      true,
    );
    for (let n = 5; n < 14; n++) {
      await db.query("INSERT INTO auth.sessions(id,user_id) VALUES ($1,$2)", [
        sid(n),
        owner,
      ]);
      assertEquals(
        await value(db, "SELECT public.sign_out_own_device($1) v", [
          `session:${sid(n)}`,
        ]),
        true,
      );
    }
    await assertRejects(
      () => db.query("SELECT public.sign_out_own_device('desktop')"),
      Error,
      "rate_limited",
    );
    assertEquals(
      await value(
        db,
        "SELECT jsonb_array_length(sign_out_audit) v FROM public.user_devices WHERE device_id='phone'",
      ),
      10,
    );
    await db.exec("UPDATE public.user_devices SET sign_out_audit='[]'");
    await db.query("INSERT INTO auth.sessions(id,user_id) VALUES ($1,$2)", [
      sid(15),
      owner,
    ]);
    await login(db, owner, sid(15));
    await db.query(
      "SELECT public.register_own_device_session('desktop','Studio','windows')",
    );
    await login(db, owner, sid(1));
    assertEquals(
      await value(
        db,
        "SELECT count(*)::int v FROM public.list_own_signed_in_devices()",
      ),
      3,
    );
    await db.query("SELECT public.sign_out_own_device('desktop')");
    assertEquals(
      await value(
        db,
        "SELECT count(*)::int v FROM auth.sessions WHERE user_id='" + owner +
          "'",
      ),
      2,
    );
  } finally {
    await db.close();
  }
});

Deno.test("live-session policies keep ownership and reject expired sessions", async () => {
  const db = await database();
  try {
    await db.exec("SET ROLE authenticated");
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM public.sync_probe"),
      1,
    );
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM public.user_devices"),
      2,
    );
    await db.exec("RESET ROLE");
    await login(db, other, sid(3));
    await db.exec("SET ROLE authenticated");
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM public.sync_probe"),
      0,
    );
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM public.user_devices"),
      0,
    );
    await db.exec("RESET ROLE");
    await login(db, owner, sid(1));
    await db.query(
      "UPDATE auth.sessions SET not_after = now() - interval '1 second' WHERE id = $1",
      [sid(1)],
    );
    await db.exec("SET ROLE authenticated");
    assertEquals(
      await value(db, "SELECT public.is_own_auth_session_live() v"),
      false,
    );
    assertEquals(
      await value(db, "SELECT count(*)::int v FROM public.sync_probe"),
      0,
    );
    await db.query(
      "SELECT set_config('request.path', '/rpc/is_own_auth_session_live', false)",
    );
    await db.query("SELECT public.require_live_auth_session()");
    await db.query(
      "SELECT set_config('request.path', '/rpc/sign_out_own_device', false)",
    );
    await assertRejects(
      () => db.query("SELECT public.require_live_auth_session()"),
      Error,
      "device_session_revoked",
    );
    await db.exec("RESET ROLE; SET ROLE anon");
    for (
      const sql of [
        "SELECT public.is_own_auth_session_live()",
        "SELECT public.list_own_signed_in_devices()",
        "SELECT public.sign_out_own_device('desktop')",
        "SELECT public.register_own_device_session('x','x','linux')",
      ]
    ) {
      await assertRejects(() => db.query(sql), Error, "permission denied");
    }
  } finally {
    await db.close();
  }
});

Deno.test("managed storage internals have no device policy; all app RLS tables do", async () => {
  const db = await database();
  try {
    assertEquals(
      await value(
        db,
        "SELECT count(*)::int v FROM pg_policies WHERE schemaname='storage' AND tablename='migrations' AND policyname='live_device_session'",
      ),
      0,
    );
    assertEquals(
      await value(
        db,
        `SELECT count(*)::int v FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE c.relrowsecurity AND c.relkind IN ('r','p')
      AND (n.nspname='public' OR (n.nspname='storage' AND c.relname='objects'))
      AND NOT EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid=c.oid AND p.polname='live_device_session' AND NOT p.polpermissive)`,
      ),
      0,
    );
  } finally {
    await db.close();
  }
});
Deno.test("copied device metadata keeps two sessions separately revocable", async () => {
  const db = await database();
  try {
    await login(db, owner, sid(4));
    await db.query(
      "SELECT public.register_own_device_session('phone','Restored phone','android')",
    );
    const devices =
      (await db.query<{ device_id: string; is_current_device: boolean }>(
        "SELECT * FROM public.list_own_signed_in_devices()",
      )).rows;
    assertEquals(devices.length, 3);
    assertEquals(devices.filter((d) => d.is_current_device).length, 1);
    assertEquals(
      devices.find((d) => d.device_id === "phone")?.is_current_device,
      false,
    );
    assertEquals(
      await value(db, "SELECT public.sign_out_own_device('phone') v"),
      true,
    );
    assertEquals(
      await value(db, "SELECT public.is_own_auth_session_live() v"),
      true,
    );
  } finally {
    await db.close();
  }
});
Deno.test("a live session can move only its own binding after identity repair", async () => {
  const db = await database();
  try {
    await db.query(
      "SELECT public.register_own_device_session('new-install','Phone','android')",
    );
    assertEquals(
      await value(
        db,
        "SELECT count(*)::int v FROM public.user_devices WHERE $1::uuid=ANY(auth_session_ids)",
        [sid(1)],
      ),
      1,
    );
    assertEquals(
      await value(
        db,
        "SELECT device_id v FROM public.list_own_signed_in_devices() WHERE is_current_device",
      ),
      "new-install",
    );
    await login(db, owner, sid(2));
    assertEquals(
      await value(
        db,
        "SELECT device_id v FROM public.list_own_signed_in_devices() WHERE is_current_device",
      ),
      "desktop",
    );
  } finally {
    await db.close();
  }
});

Deno.test("failed install rolls back the hook, functions, columns and grants together", async () => {
  const db = await database({ install: false });
  try {
    const sql = await Deno.readTextFile(
      new URL(
        "../../migrations/20260929120000_device_session_management.sql",
        import.meta.url,
      ),
    );
    const broken = sql.replace(
      "NOTIFY pgrst, 'reload config';",
      "NOTIFY pgrst, 'reload config'; SELECT 1/0;",
    );
    await assertRejects(() => db.exec(broken), Error, "division by zero");
    await db.exec("ROLLBACK");
    assertEquals(
      await value(
        db,
        "SELECT to_regprocedure('public.require_live_auth_session()') v",
      ),
      null,
    );
    assertEquals(
      await value(
        db,
        "SELECT count(*)::int v FROM information_schema.columns WHERE table_name='user_devices' AND column_name='auth_session_ids'",
      ),
      0,
    );
    assertEquals(
      await value(
        db,
        "SELECT count(*)::int v FROM pg_db_role_setting r, LATERAL unnest(r.setconfig) s WHERE s LIKE 'pgrst.db_pre_request=%'",
      ),
      0,
    );
    assertEquals(
      await value(
        db,
        "SELECT has_table_privilege('authenticated','public.user_devices','UPDATE') v",
      ),
      true,
    );
  } finally {
    await db.close();
  }
});
Deno.test("install can be rerun and raw session/audit columns stay private", async () => {
  const db = await database();
  try {
    await db.exec(
      await Deno.readTextFile(
        new URL(
          "../../migrations/20260929120000_device_session_management.sql",
          import.meta.url,
        ),
      ),
    );
    await db.exec("SET ROLE authenticated");
    await db.query("SELECT device_id FROM public.user_devices");
    for (const column of ["auth_session_ids", "sign_out_audit"]) {
      await assertRejects(
        () => db.query(`SELECT ${column} FROM public.user_devices`),
        Error,
        "permission denied",
      );
    }
    await assertRejects(
      () => db.query("SELECT * FROM public.user_devices"),
      Error,
      "permission denied",
    );
  } finally {
    await db.close();
  }
});
