// SPDX-License-Identifier: MIT
/** @type {import('next').NextConfig} */
const nextConfig = {
  // NO output:'export' — we need full SSR for server-side Supabase calls
  poweredByHeader: false,
  reactStrictMode: true,
  // The floating dev badge covers the navigation footer; dev-only setting.
  devIndicators: false,
};

module.exports = nextConfig;
