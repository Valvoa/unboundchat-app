// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { beforeEach, describe, test } from 'node:test';
// @ts-expect-error -- Bun supplies module mocking at runtime; this project
// intentionally does not add @types/bun solely for one test helper.
import { mock } from 'bun:test';

let authenticated = false;
let adminClientCreations = 0;
let supabaseFromCalls = 0;
const equalityFilters: Array<[string, string]> = [];

const query = {
  select() {
    return query;
  },
  gte() {
    return query;
  },
  lt() {
    return query;
  },
  order() {
    return query;
  },
  range() {
    return query;
  },
  eq(column: string, value: string) {
    equalityFilters.push([column, value]);
    return query;
  },
  then<TResult1 = { data: unknown[]; error: null; count: number }>(
    onfulfilled?:
      | ((
          value: { data: unknown[]; error: null; count: number }
        ) => TResult1 | PromiseLike<TResult1>)
      | null
  ) {
    return Promise.resolve({ data: [], error: null, count: 0 }).then(
      onfulfilled
    );
  },
};

mock.module('@/lib/auth/admin-guard', () => ({
  jsonError: (error: string, status: number) =>
    Response.json({ error }, { status }),
  jsonOk: (body: unknown) => Response.json(body),
  logAdminRouteError: () => {},
  requireAdmin: async () =>
    authenticated
      ? {
          ok: true as const,
          user: { id: 'admin' },
          adminEmail: 'admin@example.invalid',
          supabase: {},
        }
      : {
          ok: false as const,
          response: Response.json({ error: 'UNAUTHORIZED' }, { status: 401 }),
        },
}));

mock.module('@/lib/supabase/server', () => ({
  createAdminClient: () => {
    adminClientCreations += 1;
    return {
      from: () => {
        supabaseFromCalls += 1;
        return query;
      },
    };
  },
}));

const { GET } = await import(
  '../app/api/supabase/developer-contacts/route'
);

beforeEach(() => {
  authenticated = false;
  adminClientCreations = 0;
  supabaseFromCalls = 0;
  equalityFilters.length = 0;
});

describe('developer contacts admin route', () => {
  test('requires an authenticated admin before validation or Supabase access', async () => {
    const response = await GET(
      new Request(
        'https://admin.example.invalid/api/supabase/developer-contacts?days=0'
      )
    );

    assert.equal(response.status, 401);
    assert.deepEqual(await response.json(), { error: 'UNAUTHORIZED' });
    assert.equal(adminClientCreations, 0);
    assert.equal(supabaseFromCalls, 0);
  });

  test('matches app-logs pagination and version validation errors', async () => {
    authenticated = true;
    const cases: Array<[string, string]> = [
      ['days=0', 'INVALID_DAYS'],
      ['limit=201', 'INVALID_LIMIT'],
      ['offset=100001', 'INVALID_OFFSET'],
      [`version=${'v'.repeat(65)}`, 'INVALID_VERSION'],
    ];

    for (const [queryString, error] of cases) {
      const response = await GET(
        new Request(
          `https://admin.example.invalid/api/supabase/developer-contacts?${queryString}`
        )
      );
      assert.equal(response.status, 400);
      assert.deepEqual(await response.json(), { error });
    }
    assert.equal(adminClientCreations, 0);
    assert.equal(supabaseFromCalls, 0);
  });

  test('applies validated support filters to the service-role query', async () => {
    authenticated = true;
    const response = await GET(
      new Request(
        'https://admin.example.invalid/api/supabase/developer-contacts' +
          '?reason=bug&platform=android&version=1.5.92%2B477'
      )
    );

    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { rows: [], total: 0, limit: 50, offset: 0 });
    assert.equal(adminClientCreations, 1);
    assert.equal(supabaseFromCalls, 1);
    assert.deepEqual(equalityFilters, [
      ['reason', 'bug'],
      ['platform', 'android'],
      ['app_version', '1.5.92+477'],
    ]);
  });
});
