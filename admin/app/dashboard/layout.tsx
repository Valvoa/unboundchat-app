// SPDX-License-Identifier: MIT
import { cookies } from 'next/headers';
import Sidebar from '@/components/sidebar';
import { RAIL_COOKIE, THEME_COOKIE, readRailCollapsed, readThemePreference } from '@/lib/theme';

export default async function DashboardLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  const store = await cookies();
  const theme = readThemePreference(store.get(THEME_COOKIE)?.value);
  const railCollapsed = readRailCollapsed(store.get(RAIL_COOKIE)?.value);
  return (
    <div className="min-h-screen">
      <a href="#main" className="sr-only focus:not-sr-only focus:fixed focus:left-4 focus:top-4 focus:z-50 focus:rounded-lg focus:bg-raised focus:px-4 focus:py-2 focus:text-sm focus:shadow-pop">
        Skip to content
      </a>
      <div className="md:flex">
        <Sidebar theme={theme} railCollapsed={railCollapsed} />
        <main id="main" tabIndex={-1} className="min-w-0 flex-1 px-4 pb-16 pt-6 sm:px-6 md:px-10 md:pt-10">
          <div className="mx-auto max-w-[1280px]">{children}</div>
        </main>
      </div>
    </div>
  );
}
