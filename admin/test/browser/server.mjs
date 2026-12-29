// SPDX-License-Identifier: MIT
import path from 'node:path';

export function createFixtureServer({ root, output, healthyHealth }) {
  let healthResponse = () => Response.json(healthyHealth);
  const server = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch(request) {
    const url = new URL(request.url);
    const fonts = { '/fonts/sans': 'InterVariable.woff2', '/fonts/display': 'InstrumentSerif-Regular.ttf', '/fonts/mono': 'JetBrainsMono-Variable.ttf' };
    if (Object.hasOwn(fonts, url.pathname)) return new Response(Bun.file(path.join(root, 'admin/app/fonts', fonts[url.pathname])), { headers: { 'Content-Type': url.pathname === '/fonts/sans' ? 'font/woff2' : 'font/ttf' } });
    if (url.pathname === '/brand/logo.svg') return new Response(Bun.file(path.join(root, 'admin/public/brand/logo.svg')), { headers: { 'Content-Type': 'image/svg+xml' } });
    if (url.pathname === '/fixture-health') return healthResponse();
    if (url.pathname === '/api/supabase/app-logs') return Response.json({ rows: [], total: 0, limit: 100, offset: 0 });
    if (url.pathname === '/admin.js') return new Response(Bun.file(`${output}/admin/ui-state.fixture.js`), { headers: { 'Content-Type': 'text/javascript' } });
    if (url.pathname === '/website.js') return new Response(Bun.file(`${output}/website/download.fixture.js`), { headers: { 'Content-Type': 'text/javascript' } });
    if (url.pathname === '/style.css') return new Response(Bun.file(`${output}/style.css`), { headers: { 'Content-Type': 'text/css' } });
    return new Response(`<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><link rel="stylesheet" href="/style.css"><style>@font-face{font-family:FixtureSans;src:url('/fonts/sans');font-weight:100 900}@font-face{font-family:FixtureDisplay;src:url('/fonts/display')}@font-face{font-family:FixtureMono;src:url('/fonts/mono');font-weight:100 800}:root{--font-sans:FixtureSans;--font-display:FixtureDisplay;--font-mono:FixtureMono}</style></head><body><div id="root"></div><script type="module" src="/${url.pathname === '/download' ? 'website' : 'admin'}.js"></script></body></html>`, { headers: { 'Content-Type': 'text/html' } });
  } });
  return { server, setHealthResponse(response) { healthResponse = response; } };
}
