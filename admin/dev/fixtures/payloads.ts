// SPDX-License-Identifier: MIT
// Representative, deterministic data in the exact shapes the SQL functions,
// PostgREST tables and Sentry return. Every number and person here is invented.

export type Scenario = 'default' | 'empty' | 'error' | 'slow';

const DAY = 86_400_000;

function rng(seed: number) {
  let t = seed >>> 0;
  return () => {
    t += 0x6d2b79f5;
    let r = Math.imul(t ^ (t >>> 15), 1 | t);
    r ^= r + Math.imul(r ^ (r >>> 7), 61 | r);
    return ((r ^ (r >>> 14)) >>> 0) / 4294967296;
  };
}

function hashSeed(text: string): number {
  let h = 2166136261;
  for (let i = 0; i < text.length; i += 1) h = Math.imul(h ^ text.charCodeAt(i), 16777619);
  return h >>> 0;
}

const int = (r: () => number, min: number, max: number) => Math.floor(min + r() * (max - min + 1));
const pick = <T,>(r: () => number, list: readonly T[]): T => list[Math.floor(r() * list.length)];
const round = (value: number, digits = 4) => Number(value.toFixed(digits));

function utcMidnight(now: Date, offsetDays = 0): Date {
  return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() + offsetDays));
}

const isoDate = (date: Date) => date.toISOString().slice(0, 10);

function windowFor(days: number, now: Date) {
  return {
    days,
    start_date: isoDate(utcMidnight(now, -(days - 1))),
    end_date_exclusive: isoDate(utcMidnight(now, 1)),
  };
}

function daysBack(days: number, now: Date): Date[] {
  return Array.from({ length: days }, (_, i) => utcMidnight(now, -(days - 1 - i)));
}

function mondayOf(date: Date): Date {
  const day = (date.getUTCDay() + 6) % 7;
  return new Date(date.getTime() - day * DAY);
}

export function uuid(n: number): string {
  const hex = n.toString(16).padStart(12, '0');
  return `5c1f0e2a-7b3d-4c8e-9a1f-${hex}`;
}

const FIRST = ['ana', 'luka', 'mia', 'ivan', 'sara', 'marko', 'petra', 'noah', 'lea', 'david', 'emma', 'filip',
  'nina', 'tom', 'eva', 'jan', 'iris', 'leo', 'maja', 'adam', 'kate', 'omar', 'yuki', 'priya', 'jonas', 'sofia'];
const LAST = ['horvat', 'kovac', 'novak', 'babic', 'marin', 'schmidt', 'meyer', 'rossi', 'silva', 'tanaka',
  'patel', 'nguyen', 'berg', 'lopez', 'weber', 'costa', 'jensen', 'moreau'];
const DOMAINS = ['gmail.com', 'proton.me', 'icloud.com', 'outlook.com', 'hey.com', 'fastmail.com', 'studio.hr', 'lab.dev'];

export const TOTAL_ACCOUNTS = 500;
const BUCKETS = { paying: 40, grace: 5, trial: 15, promo: 20, free: 420 } as const;
type Bucket = keyof typeof BUCKETS;

interface Account {
  user_id: string;
  email: string;
  bucket: Bucket;
  created: number;
  lastSignIn: number | null;
  lastSync: number | null;
  devices: number;
  conversations: number;
  messages: number;
  attachments: number;
  storage: number;
  plan: string | null;
  store: string | null;
  status: string | null;
  autoRenew: boolean | null;
  expires: number | null;
  promoReason: string | null;
  lastUsed: number | null;
  linked: number;
  s7: number;
  m7: number;
  s30: number;
  m30: number;
}

let accountCache: { day: string; rows: Account[] } | null = null;

// Last used and recent activity per account, from its own seed so the other
// account fields stay stable. Paying customers are mostly active this week.
function activityFor(bucket: Bucket, engaged: boolean, i: number, now: Date) {
  const r = rng(90_000 + i);
  const linked = engaged ? int(r, 1, 3) : r() < 0.35 ? 1 : 0;
  if (linked === 0) return { lastUsed: null, linked, s7: 0, m7: 0, s30: 0, m30: 0 };
  const age = bucket === 'paying' ? (r() < 0.8 ? r() * 5 : 12 + r() * 40)
    : bucket === 'trial' ? r() * 9
    : bucket === 'free' ? r() ** 0.6 * 160 : r() * 40;
  const lastUsed = now.getTime() - age * DAY;
  const s7 = age < 7 ? int(r, 1, 24) : 0;
  const s30 = age < 30 ? s7 + int(r, 0, 40) : 0;
  const perSession = int(r, 3, 16);
  return { lastUsed, linked, s7, m7: s7 * perSession, s30, m30: s30 * perSession };
}

function recencyOf(lastUsed: number | null, now: Date): string {
  if (lastUsed === null) return 'never';
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  if (lastUsed >= today) return 'today';
  if (lastUsed >= today - 6 * DAY) return 'week';
  if (lastUsed >= today - 29 * DAY) return 'month';
  return 'dormant';
}

function matchesRecency(filter: string | null, lastUsed: number | null, now: Date): boolean {
  if (!filter) return true;
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  if (filter === 'never') return lastUsed === null;
  if (lastUsed === null) return false;
  if (filter === 'today') return lastUsed >= today;
  if (filter === '7d') return lastUsed >= today - 6 * DAY;
  if (filter === '30d') return lastUsed >= today - 29 * DAY;
  return lastUsed < today - 29 * DAY;
}

function accounts(now: Date): Account[] {
  const day = isoDate(now);
  if (accountCache?.day === day) return accountCache.rows;
  const r = rng(500);
  const order: Bucket[] = [];
  (Object.keys(BUCKETS) as Bucket[]).forEach((bucket) => {
    for (let i = 0; i < BUCKETS[bucket]; i += 1) order.push(bucket);
  });
  const rows = order.map((bucket, i): Account => {
    const first = pick(r, FIRST);
    const email = `${first}.${pick(r, LAST)}${i % 7 === 0 ? int(r, 2, 99) : ''}@${pick(r, DOMAINS)}`;
    const created = now.getTime() - int(r, 1, 420) * DAY - int(r, 0, 86_000) * 1000;
    const engaged = bucket !== 'free' || r() < 0.34;
    const syncAge = bucket === 'paying' ? (r() < 0.85 ? r() * 5 : 16 + r() * 30) : r() * 160;
    const lastSync = engaged && (bucket !== 'free' || r() < 0.7) ? now.getTime() - syncAge * DAY : null;
    const conversations = engaged ? int(r, 2, bucket === 'paying' ? 420 : 90) : 0;
    const messages = conversations * int(r, 4, 22);
    const paying = bucket === 'paying' || bucket === 'grace';
    return {
      user_id: uuid(i + 1),
      email,
      bucket,
      created,
      lastSignIn: r() < 0.9 ? now.getTime() - r() * 60 * DAY : null,
      lastSync,
      devices: engaged ? int(r, 1, 3) : r() < 0.4 ? 1 : 0,
      conversations,
      messages,
      attachments: Math.floor(messages * r() * 0.05),
      storage: Math.floor(messages * (2_000 + r() * 30_000)),
      plan: paying ? (r() < 0.6 ? 'unbound_pro_monthly' : 'unbound_pro_yearly') : null,
      store: paying ? (r() < 0.7 ? 'play_store' : r() < 0.5 ? 'app_store' : 'mac_app_store') : null,
      status: paying ? (bucket === 'grace' ? 'billing_issue' : r() < 0.82 ? 'active' : 'cancelled') : null,
      autoRenew: paying ? r() < 0.8 : null,
      expires: paying ? now.getTime() + (bucket === 'grace' ? -int(r, 1, 5) : int(r, 2, 330)) * DAY
        : bucket === 'trial' ? now.getTime() + int(r, 1, 13) * DAY
        : bucket === 'promo' && r() < 0.5 ? now.getTime() + int(r, 20, 200) * DAY : null,
      promoReason: bucket === 'promo' ? pick(r, ['beta_tester', 'friend', 'review', 'lifetime', 'promo']) : null,
      ...activityFor(bucket, engaged, i, now),
    };
  });
  // A sync is app use, so no account syncs after it was last used.
  rows.forEach((row) => {
    row.lastSync = row.lastUsed === null || row.lastSync === null ? null : Math.min(row.lastSync, row.lastUsed);
  });
  accountCache = { day, rows };
  return rows;
}

const iso = (ms: number | null) => (ms === null ? null : new Date(ms).toISOString());

/* ---------------------------- overview ---------------------------- */

function aggregateStats(now: Date) {
  const rows = accounts(now);
  const storage = rows.reduce((sum, row) => sum + row.storage, 0);
  return [{
    total_users: rows.length,
    users_with_data: rows.filter((row) => row.conversations > 0).length,
    active_users_7d: 120,
    active_users_30d: 240,
    total_conversations: rows.reduce((sum, row) => sum + row.conversations, 0),
    total_messages: rows.reduce((sum, row) => sum + row.messages, 0),
    total_attachments: rows.reduce((sum, row) => sum + row.attachments, 0),
    total_storage_bytes: storage,
    total_storage_mb: round(storage / 1_048_576, 1),
  }];
}

function dauSeries(days: number, now: Date) {
  const r = rng(31);
  return daysBack(days, now).map((date, i) => {
    const weekday = date.getUTCDay();
    const base = 55 + Math.sin(i / 3.2) * 4 + (weekday === 0 || weekday === 6 ? -3 : 2) + i * 0.08;
    return { date: isoDate(date), dau: Math.max(40, Math.min(75, Math.round(base + r() * 5))) };
  });
}

function analytics(kind: string, days: number, now: Date) {
  if (kind === 'device_stats') {
    const latest = growth(30, 1, now).engagement.at(-1)!;
    return {
      dau_today: latest.dau, active_devices_7d: latest.wau, active_devices_30d: latest.mau,
      total_devices: 1_284, new_installs_today: 4, new_installs_week: 31,
    };
  }
  if (kind === 'dau') {
    const r = rng(77);
    return dauSeries(days, now).filter((_, i) => i !== 3).map(({ date, dau }) => ({
      date, dau,
      sessions: Math.round(dau * (2.1 + r() * 0.9)),
      messages: Math.round(dau * (11 + r() * 9)),
      avg_duration_min: int(r, 8, 21),
    }));
  }
  if (kind === 'feature_usage') {
    const scale = Math.min(1, days / 30) * 0.7 + 0.3;
    return [
      ['chat.send', 131, 9_840], ['model.switch', 88, 1_912], ['web_search', 64, 2_431],
      ['attachment.image', 52, 611], ['voice.dictation', 41, 734], ['agent.run', 33, 402],
      ['hermes.message', 27, 1_288], ['export.markdown', 19, 57], ['prompt.library', 17, 203],
      ['sync.manual', 15, 96], ['theme.change', 14, 31], ['folders.create', 12, 48],
      ['conversation.pin', 11, 64], ['byok.key_added', 9, 11], ['share.link', 6, 13], ['assistant.create', 4, 7],
    ].map(([feature, users, usage]) => ({
      feature: String(feature),
      unique_users: Math.round(Number(users) * scale),
      total_usage: Math.round(Number(usage) * scale),
    }));
  }
  if (kind === 'costs') {
    const r = rng(9);
    const models = [
      ['anthropic/claude-sonnet-5', 0.42], ['openai/gpt-6-mini', 0.21], ['google/gemini-3-flash', 0.13],
      ['anthropic/claude-opus-4.8', 0.11], ['deepseek/deepseek-v4', 0.06], ['mistralai/mistral-large-3', 0.04],
      ['x-ai/grok-5-fast', 0.03],
    ] as const;
    const daily = daysBack(days, now).map((date) => {
      const cost = round(1.4 + r() * 3.2, 4);
      return { date: isoDate(date), cost, search_cost: round(cost * (0.05 + r() * 0.1), 4), events: int(r, 60, 190) };
    });
    const totalCost = daily.reduce((sum, row) => sum + row.cost, 0);
    const totalSearch = daily.reduce((sum, row) => sum + row.search_cost, 0);
    const events = daily.reduce((sum, row) => sum + row.events, 0);
    const users = accounts(now).filter((row) => row.bucket === 'paying' || row.bucket === 'grace');
    const weights = users.map(() => r() ** 2.2);
    const weightTotal = weights.reduce((a, b) => a + b, 0);
    return {
      event_count: events,
      total_cost: round(totalCost),
      total_search_cost: round(totalSearch),
      total_tokens: events * 2_870,
      unique_users: users.length,
      unique_models: models.length,
      by_model: models.map(([model, share]) => ({
        model, cost: round(totalCost * share), search_cost: round(totalSearch * share), count: Math.round(events * share),
      })),
      daily_cost: daily,
      by_user: users.map((user, i) => ({
        user_id: user.user_id,
        cost: round((totalCost * weights[i]) / weightTotal),
        search_cost: round((totalSearch * weights[i]) / weightTotal),
        events: Math.max(1, Math.round((events * weights[i]) / weightTotal)),
      })).sort((a, b) => b.cost + b.search_cost - a.cost - a.search_cost).slice(0, 25),
    };
  }
  throw new Error(`unknown analytics kind ${kind}`);
}

/* ----------------------------- growth ----------------------------- */

function growth(days: number, weeks: number, now: Date) {
  const r = rng(17);
  const dau = dauSeries(days, now);
  const signups = daysBack(days, now).map((date) => {
    const n = r() < 0.18 ? 0 : int(r, 1, 6);
    return { date: isoDate(date), signups: n, sync_enabled: Math.min(n, int(r, 0, 2)) };
  });
  const engagement = dau.map((row, i) => {
    const wau = 120 + Math.round(Math.sin(i / 5) * 5 + i * 0.12 + r() * 4);
    const mau = 240 + Math.round(i * 0.35 + r() * 5);
    return { ...row, wau, mau, stickiness: round(row.dau / mau, 3) };
  });
  const thisMonday = mondayOf(utcMidnight(now));
  const retention = Array.from({ length: weeks }, (_, i) => {
    const start = new Date(thisMonday.getTime() - i * 7 * DAY);
    const ageDays = Math.floor((utcMidnight(now).getTime() - start.getTime()) / DAY);
    const installs = int(r, 22, 48);
    const eligible = (n: number) => (ageDays > n + 6 ? installs : ageDays > n ? Math.round(installs * Math.min(1, (ageDays - n) / 7)) : 0);
    const d1e = eligible(1);
    const d7e = eligible(7);
    const d30e = eligible(30);
    return {
      week_start: isoDate(start),
      installs,
      d1_eligible: d1e, d1_retained: Math.round(d1e * (0.38 + r() * 0.16)),
      d7_eligible: d7e, d7_retained: Math.round(d7e * (0.17 + r() * 0.1)),
      d30_eligible: d30e, d30_retained: Math.round(d30e * (0.07 + r() * 0.06)),
    };
  });
  return {
    window: windowFor(days, now),
    signups,
    signups_total: signups.reduce((sum, row) => sum + row.signups, 0),
    engagement,
    retention,
    distribution: {
      active_devices_30d: engagement.at(-1)?.mau ?? 0,
      platform: [
        { key: 'android', count: 100 }, { key: 'windows', count: 60 }, { key: 'ios', count: 40 },
        { key: 'macos', count: 30 }, { key: 'linux', count: 20 },
      ],
      app_version: [
        { key: '1.5.124', count: 100 }, { key: '1.5.123', count: 60 }, { key: '1.5.121', count: 40 },
        { key: '1.5.118', count: 25 }, { key: '1.5.110', count: 15 }, { key: '1.4.96', count: 10 },
      ],
      locale: [
        { key: 'en', count: 100 }, { key: 'hr', count: 30 }, { key: 'de', count: 30 }, { key: 'es', count: 25 },
        { key: 'fr', count: 20 }, { key: 'ja', count: 15 }, { key: 'pt-BR', count: 15 }, { key: 'it', count: 15 },
      ],
    },
  };
}

function funnel(days: number, now: Date) {
  const r = rng(days);
  const weeksInWindow = Math.max(1, Math.ceil(days / 7));
  const cohorts = Array.from({ length: Math.min(weeksInWindow, 13) }, (_, i) => {
    const installs = int(r, 18, 44);
    const conv = Math.round(installs * (0.66 + r() * 0.12));
    const msg = Math.round(conv * (0.78 + r() * 0.12));
    return {
      week_start: isoDate(new Date(mondayOf(utcMidnight(now)).getTime() - i * 7 * DAY)),
      installs, first_conversation: conv, first_message: msg, api_key_added: Math.round(installs * (0.07 + r() * 0.08)),
    };
  });
  const sum = (key: 'installs' | 'first_conversation' | 'first_message' | 'api_key_added') =>
    cohorts.reduce((total, row) => total + row[key], 0);
  return {
    window: windowFor(days, now),
    steps: [
      { step: 'install', devices: sum('installs') },
      { step: 'first_conversation', devices: sum('first_conversation') },
      { step: 'first_message', devices: sum('first_message') },
    ],
    api_key_added: sum('api_key_added'),
    cohorts,
  };
}

/* -------------------------- subscriptions ------------------------- */

function subscriptionRow(row: Account) {
  return {
    user_id: row.user_id, email: row.email, bucket: row.bucket, plan_id: row.plan,
    status: row.status, store: row.store, environment: row.store ? 'production' : null,
    is_pro: row.bucket !== 'free', auto_renew_enabled: row.autoRenew,
    expires_at: row.plan ? iso(row.expires) : null,
    trial_expires_at: row.bucket === 'trial' ? iso(row.expires) : null,
    promo_reason: row.promoReason,
    promo_expires_at: row.bucket === 'promo' ? iso(row.expires) : null,
    updated_at: row.plan || row.promoReason || row.bucket === 'trial' ? iso(row.created + 3 * DAY) : null,
  };
}

function subscriptions(bucket: string | null, limit: number, offset: number, now: Date) {
  const rows = accounts(now);
  const filtered = bucket ? rows.filter((row) => row.bucket === bucket) : rows;
  const order: Bucket[] = ['paying', 'grace', 'trial', 'promo', 'free'];
  const sorted = [...filtered].sort((a, b) => order.indexOf(a.bucket) - order.indexOf(b.bucket));
  return {
    as_of: now.toISOString(),
    total_users: rows.length,
    buckets: { ...BUCKETS },
    paying_by_plan: [{ key: 'unbound_pro_monthly', count: 14 }, { key: 'unbound_pro_yearly', count: 9 }],
    paying_by_store: [{ key: 'play_store', count: 15 }, { key: 'app_store', count: 5 }, { key: 'mac_app_store', count: 3 }],
    paying_by_status: [{ key: 'active', count: 19 }, { key: 'cancelled', count: 4 }],
    unverified_pro_rows: 2,
    sandbox_rows: 5,
    orphan_subscription_rows: 1,
    apple_byok_free_sync: true,
    rows_total: filtered.length,
    rows: sorted.slice(offset, offset + limit).map(subscriptionRow),
  };
}

function revenueHealth(days: number, riskDays: number, now: Date) {
  const r = rng(days * 3);
  const types = [['RENEWAL', 'applied'], ['INITIAL_PURCHASE', 'applied'], ['CANCELLATION', 'applied'],
    ['BILLING_ISSUE', 'applied'], ['EXPIRATION', 'applied'], ['PRODUCT_CHANGE', 'ignored'],
    ['TEST', 'ignored'], ['RENEWAL', 'failed']] as const;
  const events = daysBack(days, now).flatMap((date) => types
    .filter(([type, outcome]) => (type === 'RENEWAL' && outcome === 'applied' ? r() < 0.6 : outcome === 'failed' ? r() < 0.04 : r() < 0.12))
    .map(([event_type, outcome]) => ({ date: isoDate(date), event_type, outcome, count: int(r, 1, event_type === 'RENEWAL' ? 3 : 1) })));
  const totals = new Map<string, number>();
  events.forEach((row) => totals.set(`${row.event_type}|${row.outcome}`, (totals.get(`${row.event_type}|${row.outcome}`) ?? 0) + row.count));
  const atRisk = accounts(now).filter((row) => row.bucket === 'paying'
    && (row.autoRenew === false || row.status === 'cancelled')
    && row.expires !== null && row.expires - now.getTime() < riskDays * DAY);
  const extra = accounts(now).filter((row) => row.bucket === 'paying').slice(0, 3);
  const riskRows = [...atRisk, ...extra.filter((row) => !atRisk.includes(row))].slice(0, 4).map((row, i) => ({
    user_id: row.user_id, email: row.email, plan_id: row.plan, status: i === 0 ? 'cancelled' : row.status,
    auto_renew_enabled: false, expires_at: new Date(now.getTime() + [2, 5, 9, 12][i] * DAY + 3_600_000 * (i + 3)).toISOString(),
  }));
  return {
    window: windowFor(days, now),
    webhook_events: events,
    webhook_totals: [...totals.entries()].map(([key, count]) => {
      const [event_type, outcome] = key.split('|');
      return { event_type, outcome, count };
    }).sort((a, b) => b.count - a.count),
    churn: { paying_now: 23, churned_in_window: 2, churn_rate: round(2 / 25, 4) },
    at_risk: { risk_days: riskDays, total: riskRows.length, rows: riskRows },
    trials: { started_in_window: 11, still_trialing: 9, converted: 3 },
  };
}

/* ------------------------------ costs ----------------------------- */

function freeTier(days: number, now: Date) {
  const r = rng(days + 101);
  const dates = daysBack(days, now);
  const daily = dates.map((date, i) => {
    const last = i === dates.length - 1;
    const spike = i === dates.length - 9;
    const requests = spike ? 1_640 : last ? 312 : int(r, 190, 720);
    const estimated = spike ? 9.97 : last ? 2.41 : round(requests * (0.0042 + r() * 0.0036), 4);
    return {
      date: isoDate(date), requests,
      estimated_cost_usd: round(estimated, 4),
      reserved_cost_usd: last ? 0.18 : spike ? 0.06 : 0,
    };
  });
  return {
    window: windowFor(days, now),
    daily,
    reservations: [
      { state: 'settled', kind: 'chat', count: 9_812, reserved_cost_usd: 61.2, actual_cost_usd: 57.94 },
      { state: 'settled', kind: 'title', count: 1_904, reserved_cost_usd: 1.9, actual_cost_usd: 0.83 },
      { state: 'released', kind: 'chat', count: 211, reserved_cost_usd: 1.42, actual_cost_usd: 0 },
      { state: 'fail_safe_charged', kind: 'chat', count: 6, reserved_cost_usd: 0.09, actual_cost_usd: 0.09 },
      { state: 'reserved', kind: 'chat', count: 3, reserved_cost_usd: 0.05, actual_cost_usd: 0 },
    ].map((row) => ({ ...row, count: Math.max(1, Math.round(row.count * Math.min(1, days / 30))) })),
    stuck_reservations: { count: 2, reserved_cost_usd: 0.031, oldest_created_at: new Date(now.getTime() - 47 * 60_000).toISOString() },
    devices: { total: 1_106, active_in_window: 94, exhausted: 7 },
    clients: { total: 1_131, active_in_window: 97, exhausted: 7 },
  };
}

/* ----------------------------- errors ----------------------------- */

function errorAnalytics(days: number, now: Date) {
  const rows: [string, string, number, number, number][] = [
    ['1.5.124', 'android', 52, 41, 9], ['1.5.124', 'windows', 27, 18, 5], ['1.5.124', 'ios', 11, 3, 2],
    ['1.5.124', 'macos', 8, 2, 1], ['1.5.124', 'linux', 5, 6, 2],
    ['1.5.123', 'android', 24, 96, 11], ['1.5.123', 'windows', 12, 14, 3],
    ['1.5.121', 'android', 17, 38, 6], ['1.5.121', 'windows', 9, 7, 2],
    ['1.5.118', 'android', 12, 44, 5], ['1.5.110', 'windows', 6, 2, 1], ['1.4.96', 'android', 8, 19, 3],
    ['1.4.80', 'unknown', 0, 0, 0],
  ];
  return {
    window: windowFor(days, now),
    by_version: rows.map(([app_version, platform, active, errors, affected]) => ({
      app_version, platform, active_devices: active, error_count: errors, devices_with_errors: affected,
      errors_per_1000_active_devices: active > 0 ? round((errors * 1000) / active, 1) : null,
    })),
    unmatched_error_count: 23,
    top_groups: [
      ['sync_push_failed', 'SYNC_CONFLICT', 'a91f03c2', 96, 11, ['1.5.123', '1.5.121']],
      ['provider_stream_error', 'HTTP_429', '5be2d7e0', 58, 17, ['1.5.124', '1.5.123', '1.5.121']],
      ['attachment_upload_failed', 'STORAGE_TIMEOUT', 'c03a88f1', 31, 6, ['1.5.124']],
      ['hermes_relay_disconnect', 'WS_CLOSED_1006', '77e1b9a4', 24, 9, ['1.5.124', '1.5.123']],
      ['agent_tool_failed', 'TOOL_TIMEOUT', 'd4f60b3e', 17, 4, ['1.5.124']],
      ['decrypt_failed', 'BAD_MAC', '0e9c2a51', 9, 2, ['1.5.118', '1.4.96']],
      [null, 'UNHANDLED', 'f1a2b3c4', 6, 3, ['1.4.96']],
    ].map(([event, code, digest, occurrences, devices, versions], i) => ({
      event, error_code: code, stack_digest: digest, occurrences, devices,
      first_seen: new Date(now.getTime() - (days - i * 2) * DAY * 0.8).toISOString(),
      last_seen: new Date(now.getTime() - (i * 5 + 3) * 3_600_000).toISOString(),
      versions,
    })),
  };
}

/* --------------------------- ops health --------------------------- */

function opsHealth(days: number, staleDays: number, now: Date) {
  const r = rng(days + staleDays);
  const paying = accounts(now).filter((row) => row.bucket === 'paying');
  const stale = paying.filter((row) => row.lastSync === null || now.getTime() - row.lastSync > staleDays * DAY)
    .sort((a, b) => (a.lastSync ?? 0) - (b.lastSync ?? 0));
  return {
    as_of: now.toISOString(),
    sync: {
      profiles: 300, synced_7d: 120, profiles_with_failed_decryption: 3, failed_decryption_attempts: 17,
      paying_users: paying.length, stale_days: staleDays, stale_paying_users: stale.length,
      stale_rows: stale.map((row) => ({ user_id: row.user_id, email: row.email, last_sync_at: iso(row.lastSync) })),
    },
    telemetry: {
      global_daily_cap: 20_000, device_daily_cap: 500,
      app_logs_budget_bytes: 2 * 1024 ** 3, app_logs_measured_bytes: Math.round(1.34 * 1024 ** 3),
      capacity_guard_active: false,
      daily: daysBack(days, now).map((date, i) => ({
        date: isoDate(date),
        global_admitted: i === days - 6 ? 20_000 : int(r, 4_200, 13_800),
        devices_reporting: int(r, 38, 71),
        devices_at_cap: i === days - 6 ? 4 : r() < 0.3 ? 1 : 0,
      })),
    },
  };
}

function opsRecords(kind: string, limit: number, offset: number, now: Date) {
  const r = rng(hashSeed(kind));
  const users = accounts(now);
  if (kind === 'ai_content_reports') {
    const reasons = ['harmful', 'inaccurate', 'harmful', 'sexual', 'hate', 'other', 'inaccurate'];
    const all = Array.from({ length: 17 }, (_, i) => ({
      id: uuid(9000 + i), created_at: new Date(now.getTime() - (i * 1.7 + r()) * DAY).toISOString(),
      reason: pick(r, reasons), provider: pick(r, ['openrouter', 'openai', 'anthropic', 'free_tier']),
      model_id: pick(r, ['anthropic/claude-sonnet-5', 'openai/gpt-6-mini', 'google/gemini-3-flash']),
      message_role: 'assistant', platform: pick(r, ['android', 'windows', 'ios']),
      app_version: pick(r, ['1.5.124', '1.5.123']), has_note: r() < 0.4, has_image: r() < 0.15,
    }));
    const summary = new Map<string, number>();
    all.forEach((row) => summary.set(row.reason, (summary.get(row.reason) ?? 0) + 1));
    return { total: all.length, summary: [...summary].map(([key, count]) => ({ key, count })).sort((a, b) => b.count - a.count), rows: all.slice(offset, offset + limit) };
  }
  if (kind === 'admin_operation_events') {
    const actions = [['promo_grant', 'completed', null], ['promo_revoke', 'completed', null],
      ['user_delete', 'attempt', null], ['user_delete', 'completed', null], ['user_delete', 'failed', 'DELETE_SAGA_UNAVAILABLE'],
      ['promo_grant', 'attempt', null]] as const;
    const all = Array.from({ length: 64 }, (_, i) => {
      const [action, stage, error] = pick(r, actions);
      return {
        event_id: uuid(7000 + i), created_at: new Date(now.getTime() - (i * 0.9 + r() * 0.5) * DAY).toISOString(),
        action, stage, error_code: error, target_user_id: pick(r, users).user_id,
        operation_id: uuid(8000 + Math.floor(i / 2)),
      };
    });
    const summary = new Map<string, number>();
    all.forEach((row) => summary.set(`${row.action} · ${row.stage}`, (summary.get(`${row.action} · ${row.stage}`) ?? 0) + 1));
    return { total: all.length, summary: [...summary].map(([key, count]) => ({ key, count })).sort((a, b) => b.count - a.count), rows: all.slice(offset, offset + limit) };
  }
  const statuses = ['completed', 'completed', 'completed', 'completed', 'external_storage', 'paused'];
  const all = Array.from({ length: 9 }, (_, i) => {
    const status = statuses[i % statuses.length];
    const updated = now.getTime() - (i * 4 + r() * 3) * DAY;
    return {
      operation_id: uuid(6000 + i), user_id: uuid(5000 + i), status, caller_kind: i % 3 === 0 ? 'user' : 'admin',
      attempt_count: status === 'completed' ? 1 : int(r, 2, 6),
      last_error_code: status === 'paused' ? 'HERMES_INVENTORY_UNQUALIFIED' : null,
      hermes_verified: status === 'completed' ? i !== 2 : false,
      created_at: new Date(updated - 3_600_000).toISOString(), updated_at: new Date(updated).toISOString(),
      completed_at: status === 'completed' ? new Date(updated).toISOString() : null,
    };
  });
  const summary = new Map<string, number>();
  all.forEach((row) => summary.set(row.status, (summary.get(row.status) ?? 0) + 1));
  return { total: all.length, tombstones: 31, summary: [...summary].map(([key, count]) => ({ key, count })), rows: all.slice(offset, offset + limit) };
}

/* ------------------------------ users ----------------------------- */

function userListRow(row: Account, now: Date) {
  return {
    user_id: row.user_id, email: row.email, account_created_at: iso(row.created),
    last_sign_in_at: iso(row.lastSignIn), last_sync_at: iso(row.lastSync), device_count: row.devices,
    conversation_count: row.conversations, message_count: row.messages,
    attachment_count: row.attachments, storage_bytes: row.storage, bucket: row.bucket,
    last_used_at: iso(row.lastUsed), recency: recencyOf(row.lastUsed, now), linked_devices: row.linked,
    sessions_7d: row.s7, minutes_7d: row.m7, sessions_30d: row.s30, minutes_30d: row.m30,
  };
}

function listUsers(
  search: string | null, sort: string, limit: number, offset: number, now: Date,
  bucket: string | null = null, recency: string | null = null,
) {
  let rows = accounts(now);
  if (search) rows = rows.filter((row) => row.email.includes(search.toLowerCase()));
  if (bucket) rows = rows.filter((row) => row.bucket === bucket);
  rows = rows.filter((row) => matchesRecency(recency, row.lastUsed, now));
  const key = (row: Account): number | string => {
    if (sort === 'email') return row.email;
    if (sort === 'last_used') return -(row.lastUsed ?? 0);
    if (sort === 'created') return -row.created;
    if (sort === 'last_sign_in') return -(row.lastSignIn ?? 0);
    return -(row.lastSync ?? 0);
  };
  const sorted = [...rows].sort((a, b) => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0));
  return { total: rows.length, rows: sorted.slice(offset, offset + limit).map((row) => userListRow(row, now)) };
}

const PLATFORMS = ['android', 'android', 'android', 'windows', 'windows', 'ios', 'macos', 'linux'];

function deviceUsers(after: string | null, limit: number, now: Date) {
  const r = rng(1284);
  const all = Array.from({ length: 1_284 }, (_, i) => {
    const firstSeen = now.getTime() - int(r, 1, 400) * DAY;
    const lastActive = Math.min(now.getTime(), firstSeen + r() ** 3 * 400 * DAY);
    const sessions = int(r, 1, 900);
    const version = pick(r, ['1.5.124', '1.5.124', '1.5.123', '1.5.121', '1.5.118', '1.4.96']);
    return {
      device_id: `d${(0x1a2b3c + i * 7919).toString(16).padStart(8, '0')}${(i * 31).toString(16).padStart(4, '0')}`,
      last_active: new Date(lastActive).toISOString(), first_seen: new Date(firstSeen).toISOString(),
      total_sessions: sessions, total_messages: Math.round(sessions * (2 + r() * 12)),
      total_duration_seconds: sessions * int(r, 120, 900), active_days: Math.min(sessions, int(r, 1, 180)),
      latest_version: version, platform: pick(r, PLATFORMS), installed_at: new Date(firstSeen).toISOString(),
      install_version: '1.4.80',
      sessions_30d: now.getTime() - lastActive < 30 * DAY ? Math.min(sessions, int(r, 1, 60)) : 0,
      minutes_30d: 0,
      signed_in: r() < 0.13,
    };
  }).map((row) => ({ ...row, minutes_30d: row.sessions_30d * 7 })).sort((a, b) => (a.device_id < b.device_id ? -1 : 1));
  const start = after ? all.findIndex((row) => row.device_id > after) : 0;
  return start < 0 ? [] : all.slice(start, start + limit);
}

function userDetail(userId: string, now: Date) {
  const row = accounts(now).find((account) => account.user_id === userId) ?? accounts(now)[0];
  const r = rng(hashSeed(userId));
  const events = row.bucket === 'paying' ? int(r, 400, 1_600) : int(r, 0, 60);
  const cost = round(events * (0.004 + r() * 0.01), 4);
  return {
    user: {
      user_id: userId, email: row.email, account_created_at: iso(row.created),
      last_sign_in_at: iso(row.lastSignIn), last_sync_at: iso(row.lastSync),
      sync_enabled_at: row.lastSync ? iso(row.created + 2 * DAY) : null,
      device_count: Math.max(row.devices, 2), failed_decryption_attempts: row.bucket === 'paying' ? 0 : int(r, 0, 2),
    },
    counts: {
      conversations: row.conversations, messages: row.messages, attachments: row.attachments,
      storage_bytes: row.storage, agent_runs: int(r, 0, 60), support_submissions: int(r, 0, 2),
    },
    subscription: {
      bucket: row.bucket, plan_id: row.plan, status: row.status, is_pro: row.bucket !== 'free', store: row.store,
      environment: row.store ? 'production' : null, auto_renew_enabled: row.autoRenew,
      started_at: row.plan ? iso(row.created + 5 * DAY) : null, expires_at: row.plan ? iso(row.expires) : null,
      trial_started_at: row.plan || row.bucket === 'trial' ? iso(row.created + 2 * DAY) : null,
      trial_expires_at: row.plan || row.bucket === 'trial' ? iso(row.created + 9 * DAY) : null,
      has_promo_access: row.bucket === 'promo', promo_reason: row.promoReason,
      promo_expires_at: row.bucket === 'promo' ? iso(row.expires) : null,
      promo_granted_at: row.bucket === 'promo' ? iso(row.created + DAY) : null,
      updated_at: iso(row.created + 5 * DAY),
    },
    activity: {
      last_used_at: iso(row.lastUsed), recency: recencyOf(row.lastUsed, now),
      sessions_7d: row.s7, minutes_7d: row.m7, sessions_30d: row.s30, minutes_30d: row.m30,
      messages_30d: row.s30 * 4,
    },
    devices: [
      { device_id: 'a3f1c9d2e8b7', device_name: 'Pixel 9 Pro', platform: 'android', app_version: '1.5.123',
        is_active: true, first_registered_at: iso(row.created + 2 * DAY), last_active_at: iso(row.lastSync ?? row.created),
        last_used_at: iso(row.lastUsed), last_seen_version: '1.5.124',
        sessions_30d: Math.ceil(row.s30 * 0.7), minutes_30d: Math.ceil(row.m30 * 0.7), messages_30d: Math.ceil(row.s30 * 0.7) * 4,
        active_days_30d: Math.min(30, Math.ceil(row.s30 * 0.4)) },
      { device_id: '7b2e0f4a91cc', device_name: 'Studio desktop', platform: 'windows', app_version: '1.5.123',
        is_active: true, first_registered_at: iso(row.created + 30 * DAY), last_active_at: iso(now.getTime() - 3 * DAY),
        last_used_at: iso(now.getTime() - 3 * DAY - 4 * 3_600_000), last_seen_version: '1.5.123',
        sessions_30d: Math.floor(row.s30 * 0.3), minutes_30d: Math.floor(row.m30 * 0.3), messages_30d: Math.floor(row.s30 * 0.3) * 4,
        active_days_30d: Math.min(30, Math.floor(row.s30 * 0.2)) },
      { device_id: '0c9d8e7f6a5b', device_name: null, platform: 'ios', app_version: '1.5.110',
        is_active: false, first_registered_at: iso(row.created + 40 * DAY), last_active_at: iso(now.getTime() - 71 * DAY),
        last_used_at: iso(now.getTime() - 71 * DAY), last_seen_version: '1.5.110',
        sessions_30d: 0, minutes_30d: 0, messages_30d: 0, active_days_30d: 0 },
    ],
    free_tier: { devices: 1, messages_used: int(r, 10, 60), total_cost_usd: round(r() * 0.4, 4), exhausted_devices: 0, last_used_at: iso(row.created + 6 * DAY) },
    costs: { window_days: 90, events, cost, search_cost: round(cost * 0.08, 4), prompt_tokens: events * 2_100, completion_tokens: events * 640 },
    deletion: { receipt: null, tombstoned: false },
  };
}

function inactiveUsers(days: number, now: Date) {
  return accounts(now)
    .filter((row) => row.lastSync === null || now.getTime() - row.lastSync > days * DAY)
    .map((row) => ({
      user_id: row.user_id, email: row.email, last_sync_at: iso(row.lastSync), last_sign_in_at: iso(row.lastSignIn),
      days_inactive: Math.floor((now.getTime() - (row.lastSync ?? row.lastSignIn ?? row.created)) / DAY),
      conversation_count: row.conversations, message_count: row.messages, storage_bytes: row.storage,
    }))
    .sort((a, b) => (b.days_inactive ?? 0) - (a.days_inactive ?? 0));
}

function promoUsers(now: Date) {
  return accounts(now).filter((row) => row.bucket === 'promo').map((row, i) => ({
    user_id: row.user_id, email: row.email, promo_reason: row.promoReason ?? 'promo',
    expires_at: iso(row.expires), granted_by: 'owner@unboundchat.app',
    granted_at: new Date(now.getTime() - (i * 9 + 2) * DAY).toISOString(),
  }));
}

/* ----------------------------- tables ----------------------------- */

const LOG_EVENTS = [
  ['error', 'sync_push_failed', 'SYNC_CONFLICT', 'Push rejected: remote revision is newer'],
  ['error', 'provider_stream_error', 'HTTP_429', 'Provider rate limit while streaming'],
  ['warning', 'attachment_upload_slow', null, 'Attachment upload exceeded 8s'],
  ['info', 'app_start', null, 'Cold start completed'],
  ['info', 'sync_completed', null, 'Sync round finished'],
  ['debug', 'model_catalog_refresh', null, 'Catalog refreshed from cache'],
  ['fatal', 'isolate_crash', 'UNHANDLED', 'Unhandled exception in background isolate'],
  ['warning', 'hermes_reconnect', 'WS_CLOSED_1006', 'Relay socket closed, reconnecting'],
  ['error', 'attachment_upload_failed', 'STORAGE_TIMEOUT', 'Upload timed out after 3 retries'],
] as const;

function appLogs(filters: Record<string, string>, now: Date) {
  const r = rng(4242);
  const all = Array.from({ length: 342 }, (_, i) => {
    const [level, event, code, message] = pick(r, LOG_EVENTS);
    const failing = level === 'error' || level === 'fatal';
    return {
      id: uuid(20_000 + i), level, message, event, error_code: code,
      error: failing ? `${code}: ${message.toLowerCase()}` : null,
      stack_trace: failing ? `#0      SyncEngine.push (package:unboundchat/services/sync/sync_engine.dart:412:7)\n#1      _Pipeline.run (package:unboundchat/services/sync/pipeline.dart:88:12)\n#2      Isolate.run.<anonymous closure> (dart:isolate:1024:3)` : null,
      stack_digest: failing ? pick(r, ['a91f03c2', '5be2d7e0', 'c03a88f1']) : null,
      device_id: `d${int(r, 0x10000000, 0xffffffff).toString(16)}`,
      device_model: pick(r, ['Pixel 9 Pro', 'Galaxy S25', 'Surface Laptop 7', 'iPhone 17', 'MacBook Air M4', 'ThinkPad X1']),
      os_version: pick(r, ['Android 16', 'Windows 11 24H2', 'iOS 26.1', 'macOS 26', 'Ubuntu 26.04']),
      app_version: pick(r, ['1.5.124', '1.5.124', '1.5.123', '1.5.121']),
      fields: failing ? { attempt: int(r, 1, 3), conversation_count: int(r, 1, 400) } : null,
      extra_data: null,
      created_at: new Date(now.getTime() - i * (6.5 * 3_600_000 / 12) - r() * 600_000).toISOString(),
    };
  });
  return all.filter((row) => Object.entries(filters).every(([column, value]) => String((row as Record<string, unknown>)[column]) === value));
}

function developerContacts(filters: Record<string, string>, now: Date) {
  const r = rng(5151);
  const notes = [
    'Sync keeps saying "conflict" after I edited the same chat on my laptop and phone. Nothing is lost but the banner never goes away.',
    'Would love a way to pin the model per folder. I keep switching back to Sonnet for code.',
    'The voice dictation stops after ~60 seconds even if I keep talking.',
    'Hermes message arrived twice on Windows, once on Android. Screenshot attached in logs.',
    'Great app! The free tier ran out mid-answer though — could it finish the message?',
    'Attachment preview is blank for HEIC photos from my iPhone.',
    null,
  ];
  const all = Array.from({ length: 23 }, (_, i) => ({
    id: uuid(30_000 + i), created_at: new Date(now.getTime() - (i * 0.27 + r() * 0.2) * DAY).toISOString(),
    device_id: `d${int(r, 0x10000000, 0xffffffff).toString(16)}`, session_id: `s${int(r, 100000, 999999)}`,
    user_id: r() < 0.5 ? pick(r, accounts(now)).user_id : null,
    app_version: pick(r, ['1.5.124', '1.5.123', '1.5.121']), platform: pick(r, ['android', 'windows', 'ios', 'macos']),
    os_version: pick(r, ['Android 16', 'Windows 11', 'iOS 26.1']), locale: pick(r, ['en', 'hr', 'de', 'es']),
    reason: pick(r, ['bug', 'bug', 'feature_request', 'feedback', 'bad_response']),
    user_note: pick(r, notes), provider: r() < 0.6 ? pick(r, ['openrouter', 'free_tier', 'anthropic']) : null,
    model_id: r() < 0.6 ? pick(r, ['anthropic/claude-sonnet-5', 'openai/gpt-6-mini']) : null,
    conversation_local_id: null, message_local_id: null,
    message_role: r() < 0.5 ? 'assistant' : null, message_status: r() < 0.5 ? 'complete' : null,
    content_excerpt: r() < 0.3 ? 'Here is a summary of the three approaches you asked about…' : null,
    image_url: null,
    logs: r() < 0.4 ? '12:01:44 sync: push rejected (SYNC_CONFLICT)\n12:01:45 sync: retry 1/3\n12:01:49 sync: gave up' : null,
    metadata: { theme: pick(r, ['dark', 'light', 'system']), accent: pick(r, ['blue', 'violet', 'teal']) },
  }));
  return all.filter((row) => Object.entries(filters).every(([column, value]) => String((row as Record<string, unknown>)[column]) === value));
}

function costEvents(now: Date) {
  const r = rng(6161);
  return Array.from({ length: 1_205 }, (_, i) => {
    const prompt = int(r, 400, 9_000);
    const completion = int(r, 80, 2_400);
    return {
      model_id: pick(r, ['anthropic/claude-sonnet-5', 'openai/gpt-6-mini', 'google/gemini-3-flash', 'anthropic/claude-opus-4.8']),
      cost: round(prompt * 0.000003 + completion * 0.000015, 6), search_cost: r() < 0.15 ? 0.004 : 0,
      prompt_tokens: prompt, completion_tokens: completion,
      event_created_at: new Date(now.getTime() - i * 1.7 * 3_600_000 - r() * 3_000_000).toISOString(),
    };
  });
}

/* ------------------------------ sentry ---------------------------- */

function sentryIssues(limit: number, now: Date) {
  const all = [
    ['StateError: Bad state: Stream has already been listened to', 'ChatStreamController.attach', 'error', 214, 19],
    ['SocketException: Connection reset by peer', 'HermesRelayClient._onDone', 'error', 131, 23],
    ['PlatformException(sqlite_error, database is locked)', 'DriftIsolate.open', 'fatal', 42, 6],
    ['FlutterError: A RenderFlex overflowed by 14 pixels on the right', 'ModelPickerSheet.build', 'warning', 38, 11],
    ['TimeoutException after 0:00:30.000000: Future not completed', 'AttachmentUploader.upload', 'error', 29, 7],
    ['FormatException: Unexpected character (at character 1)', 'OpenRouterCatalog.parse', 'error', 12, 4],
    ['MissingPluginException(No implementation found for method getApplicationSupportDirectory)', 'PathProvider', 'warning', 6, 2],
  ].map(([title, culprit, level, count, users], i) => ({
    id: String(6_100_000 + i), title, culprit, count: String(count), userCount: users,
    lastSeen: new Date(now.getTime() - (i * 3 + 1) * 3_600_000).toISOString(), level,
    status: 'unresolved', permalink: `https://sentry.io/organizations/unbound/issues/${6_100_000 + i}/`,
  }));
  return { body: all.slice(0, limit), hits: 61 };
}

function sentryStats(since: number, now: Date) {
  const r = rng(since % 1000);
  const days = Math.max(1, Math.round((utcMidnight(now, 1).getTime() / 1000 - since) / 86_400));
  return Array.from({ length: days }, (_, i) => {
    const ts = since + i * 86_400;
    const spike = i === days - 11 ? 140 : 0;
    return [ts, int(r, 8, 34) + spike];
  });
}

/* ------------------------------ router ---------------------------- */

export interface FixtureRequest {
  kind: 'rpc' | 'table' | 'sentry-issues' | 'sentry-stats';
  name: string;
  args: Record<string, unknown>;
  query: URLSearchParams;
}

export type FixtureResult =
  | { status: number; body: unknown; total?: number; hits?: number };

function num(value: unknown, fallback: number): number {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

function emptyFor(request: FixtureRequest, now: Date): unknown {
  const { name, args } = request;
  const days = num(args.p_days, 30);
  if (request.kind === 'table' || name === 'admin_get_inactive_users' || name === 'list_promo_users'
    || name === 'admin_get_device_users') return [];
  if (request.kind === 'sentry-issues') return [];
  if (request.kind === 'sentry-stats') return [];
  if (name === 'admin_get_analytics') {
    if (args.p_kind === 'device_stats') {
      return { dau_today: 0, active_devices_7d: 0, active_devices_30d: 0, total_devices: 0, new_installs_today: 0, new_installs_week: 0 };
    }
    if (args.p_kind === 'costs') {
      return { event_count: 0, total_cost: 0, total_search_cost: 0, total_tokens: 0, unique_users: 0, unique_models: 0, by_model: [], daily_cost: [], by_user: [] };
    }
    return [];
  }
  if (name === 'admin_get_aggregate_stats') {
    return [{ total_users: 0, users_with_data: 0, active_users_7d: 0, active_users_30d: 0, total_conversations: 0, total_messages: 0, total_attachments: 0, total_storage_bytes: 0, total_storage_mb: 0 }];
  }
  if (name === 'admin_get_growth') {
    return { window: windowFor(days, now), signups: [], signups_total: 0, engagement: [], retention: [], distribution: { active_devices_30d: 0, platform: [], app_version: [], locale: [] } };
  }
  if (name === 'admin_get_activation_funnel') {
    return { window: windowFor(days, now), steps: [{ step: 'install', devices: 0 }, { step: 'first_conversation', devices: 0 }, { step: 'first_message', devices: 0 }], api_key_added: 0, cohorts: [] };
  }
  if (name === 'admin_get_subscription_summary') {
    return { as_of: now.toISOString(), total_users: 0, buckets: { paying: 0, grace: 0, trial: 0, promo: 0, free: 0 }, paying_by_plan: [], paying_by_store: [], paying_by_status: [], unverified_pro_rows: 0, sandbox_rows: 0, orphan_subscription_rows: 0, apple_byok_free_sync: false, rows_total: 0, rows: [] };
  }
  if (name === 'admin_get_revenue_health') {
    return { window: windowFor(days, now), webhook_events: [], webhook_totals: [], churn: { paying_now: 0, churned_in_window: 0, churn_rate: null }, at_risk: { risk_days: num(args.p_risk_days, 14), total: 0, rows: [] }, trials: { started_in_window: 0, still_trialing: 0, converted: 0 } };
  }
  if (name === 'admin_get_free_tier_summary') {
    return { window: windowFor(days, now), daily: daysBack(days, now).map((d) => ({ date: isoDate(d), requests: 0, estimated_cost_usd: 0, reserved_cost_usd: 0 })), reservations: [], stuck_reservations: { count: 0, reserved_cost_usd: 0, oldest_created_at: null }, devices: { total: 0, active_in_window: 0, exhausted: 0 }, clients: { total: 0, active_in_window: 0, exhausted: 0 } };
  }
  if (name === 'admin_get_error_analytics') {
    return { window: windowFor(days, now), by_version: [], unmatched_error_count: 0, top_groups: [] };
  }
  if (name === 'admin_get_ops_health') {
    return { as_of: now.toISOString(), sync: { profiles: 0, synced_7d: 0, profiles_with_failed_decryption: 0, failed_decryption_attempts: 0, paying_users: 0, stale_days: num(args.p_stale_days, 14), stale_paying_users: 0, stale_rows: [] }, telemetry: { global_daily_cap: 20_000, device_daily_cap: 500, app_logs_budget_bytes: null, app_logs_measured_bytes: null, capacity_guard_active: false, daily: [] } };
  }
  if (name === 'admin_get_ops_records') {
    return { total: 0, summary: [], rows: [], ...(args.p_kind === 'account_deletions' ? { tombstones: 0 } : {}) };
  }
  if (name === 'admin_list_users') return { total: 0, rows: [] };
  if (name === 'admin_get_support_reasons') return { total: 0, reasons: [] };
  return null;
}

export function resolveFixture(request: FixtureRequest, scenario: Scenario, now = new Date()): FixtureResult {
  if (scenario === 'error') return { status: 500, body: { message: 'fixture failure', code: 'XX000' } };
  if (scenario === 'empty') {
    const body = emptyFor(request, now);
    return { status: 200, body, total: Array.isArray(body) ? 0 : undefined, hits: 0 };
  }
  const { name, args, query } = request;
  if (request.kind === 'sentry-issues') {
    const { body, hits } = sentryIssues(num(query.get('limit'), 25), now);
    return { status: 200, body, hits };
  }
  if (request.kind === 'sentry-stats') return { status: 200, body: sentryStats(num(query.get('since'), 0), now) };

  if (request.kind === 'table') {
    const filters: Record<string, string> = {};
    query.forEach((value, key) => {
      if (value.startsWith('eq.')) filters[key] = value.slice(3);
    });
    const rows = name === 'app_logs' ? appLogs(filters, now)
      : name === 'developer_contacts' ? developerContacts(filters, now)
      : name === 'sync_cost_events' ? costEvents(now) : [];
    const offset = num(query.get('offset'), 0);
    const limit = num(query.get('limit'), rows.length);
    return { status: 200, body: rows.slice(offset, offset + limit), total: rows.length };
  }

  const days = num(args.p_days, 30);
  switch (name) {
    case 'admin_get_aggregate_stats': return { status: 200, body: aggregateStats(now) };
    case 'admin_get_analytics': return { status: 200, body: analytics(String(args.p_kind), days, now) };
    case 'admin_get_growth': return { status: 200, body: growth(days, num(args.p_cohort_weeks, 8), now) };
    case 'admin_get_activation_funnel': return { status: 200, body: funnel(days, now) };
    case 'admin_get_subscription_summary':
      return { status: 200, body: subscriptions((args.p_bucket as string | null) ?? null, num(args.p_limit, 50), num(args.p_offset, 0), now) };
    case 'admin_get_revenue_health': return { status: 200, body: revenueHealth(days, num(args.p_risk_days, 14), now) };
    case 'admin_get_free_tier_summary': return { status: 200, body: freeTier(days, now) };
    case 'admin_get_error_analytics': return { status: 200, body: errorAnalytics(days, now) };
    case 'admin_get_ops_health': return { status: 200, body: opsHealth(days, num(args.p_stale_days, 14), now) };
    case 'admin_get_ops_records':
      return { status: 200, body: opsRecords(String(args.p_kind), num(args.p_limit, 50), num(args.p_offset, 0), now) };
    case 'admin_list_users':
      return { status: 200, body: listUsers((args.p_search as string | null) ?? null, String(args.p_sort ?? 'last_sync'), num(args.p_limit, 50), num(args.p_offset, 0), now,
        (args.p_bucket as string | null) ?? null, (args.p_recency as string | null) ?? null) };
    case 'admin_get_support_reasons': {
      const contacts = developerContacts(Object.fromEntries(
        [['platform', args.p_platform], ['app_version', args.p_version]].filter(([, v]) => typeof v === 'string'),
      ) as Record<string, string>, now).filter((row) => Date.parse(row.created_at) >= now.getTime() - num(args.p_days, 7) * DAY);
      const counts = new Map<string, number>();
      contacts.forEach((row) => counts.set(row.reason ?? 'unspecified', (counts.get(row.reason ?? 'unspecified') ?? 0) + 1));
      return { status: 200, body: { total: contacts.length, reasons: [...counts].map(([key, count]) => ({ key, count })).sort((a, b) => b.count - a.count || a.key.localeCompare(b.key)) } };
    }
    case 'admin_get_device_users':
      return { status: 200, body: deviceUsers((args.p_after_device_id as string | null) ?? null, num(args.p_limit, 200), now) };
    case 'admin_get_user_detail': return { status: 200, body: userDetail(String(args.p_user_id), now) };
    case 'admin_get_inactive_users': {
      const rows = inactiveUsers(num(args.inactive_days, 90), now);
      const offset = num(query.get('offset'), 0);
      const limit = num(query.get('limit'), rows.length);
      return { status: 200, body: rows.slice(offset, offset + limit), total: rows.length };
    }
    case 'list_promo_users': return { status: 200, body: promoUsers(now) };
    case 'grant_promo_access_by_email':
    case 'revoke_promo_access_by_email':
      return { status: 200, body: { success: true } };
    default:
      return { status: 404, body: { message: `no fixture for ${name}` } };
  }
}
