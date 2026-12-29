// SPDX-License-Identifier: MIT
import { useState } from 'react';
import { createRoot } from 'react-dom/client';
import ColumnChart from '../../components/viz/column-chart';
import TrendChart from '../../components/viz/trend-chart';
import DataTable from '../../components/data-table';
import Sidebar from '../../components/sidebar';
import LogsPage from '../../app/dashboard/logs/page';
import { WatchBoard, buildChecks } from '../../components/views/overview-view';
import { currentQueryData, useAdminQuery } from '../../lib/hooks/use-admin-query';
import * as data from '../../lib/api/admin-data';
import { errorPayload, freeTierSql, opsHealthPayload, revenuePayload, subscriptionPayload } from '../fixtures/admin-payloads';

const healthy = {
  freeTier: data.readFreeTierSummary({ ...freeTierSql, caps: { daily_cost_usd: 10, daily_requests: 2000, source: 'default' }, stuck_reservations: { count: 0, reserved_cost_usd: 0, oldest_created_at: null } }),
  errors: data.readErrorAnalytics({ ...errorPayload, by_version: [] }),
  revenue: data.readRevenueHealth({ ...revenuePayload, at_risk: { risk_days: 14, total: 0, rows: [] } }),
  subscriptions: data.readSubscriptionSummary({ ...subscriptionPayload, buckets: { ...subscriptionPayload.buckets, grace: 0, free: 7 }, limit: 50, offset: 0 }),
  quietCustomers: 0,
};
export const healthyHealth = { ...opsHealthPayload, sync: { ...opsHealthPayload.sync, profiles_with_failed_decryption: 0, stale_paying_users: 0 }, telemetry: { ...opsHealthPayload.telemetry, capacity_guard_active: false, app_logs_measured_bytes: 10, daily: [] } };

function HealthReading() {
  const health = useAdminQuery('/fixture-health', data.readOpsHealth);
  return <section id="health"><button onClick={health.reload}>Reload health</button><WatchBoard checks={buildChecks({ ...healthy, health: currentQueryData(health) })} settled={!health.loading} asOf={null} /></section>;
}

function Fixture() {
  const [points, setPoints] = useState(30);
  const [rows, setRows] = useState(41);
  const [revision, setRevision] = useState(0);
  const [sidebar, setSidebar] = useState(true);
  const labels = Array.from({ length: points }, (_, i) => `Day ${i + 1}`);
  // An explicit delayed response: controls may settle while a tooltip remains focused.
  let release: (() => void) | null = null;
  Object.assign(window, { fixture: {
    holdPoints: (next: number) => new Promise<void>(resolve => { release = () => { setPoints(next); resolve(); }; }),
    releasePoints: () => release?.(), setPoints, setRows, refreshRows: () => setRevision(value => value + 1), unmountSidebar: () => setSidebar(false),
  } });
  if (location.pathname === '/logs') return <LogsPage />;
  return <div>
    <a href="#main">Skip to content</a>
    <div className="md:flex">
      {sidebar && <Sidebar theme="light" />}
      <main id="main" tabIndex={-1} className="min-w-0 flex-1 p-8">
        <button id="background-action" onClick={() => { document.body.dataset.backgroundClicks = String(Number(document.body.dataset.backgroundClicks ?? 0) + 1); }}>Background action</button>
        <HealthReading />
        <section id="column"><ColumnChart columns={labels.map((label, i) => ({ label, value: i + 1 }))} label="Column fixture" valueLabel="Count" /></section>
        <section id="trend"><TrendChart labels={labels} series={[{ key: 'one', label: 'Count', color: 'signal', values: labels.map((_, i) => i + 1) }]} label="Trend fixture" /></section>
        <section id="table"><p id="dataset-revision">Revision {revision}</p><DataTable data={Array.from({ length: rows }, (_, i) => ({ id: i + 1, name: `Row ${i + 1}`, revision }))} columns={[{ key: 'name', header: 'Name' }]} caption="Representative rows" /></section>
      </main>
    </div>
  </div>;
}
createRoot(document.getElementById('root')!).render(<Fixture />);
