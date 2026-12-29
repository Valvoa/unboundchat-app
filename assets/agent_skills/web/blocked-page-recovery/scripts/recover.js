// Recovery ladder helpers for blocked / paywalled / WAF'd pages.
//
// JavaScript port of the network-free parts of hermes-agent@6f7a7991
// skills/web/blocked-page-recovery/scripts/recover_page.py (MIT, Nous
// Research). The Python script fetched each route itself; execute_code has no
// network, so here the agent fetches with web_extract / browser_navigate
// (directly or via tools.web_extract) and this script supplies the candidate
// URLs, parses the Wayback discovery answer, and rejects fake successes.
//
// Load with skill_view(name='blocked-page-recovery',
// file_path='scripts/recover.js') and put the source at the top of an
// execute_code call.
//
//   Recover.ladder('https://example.com/article')
//     -> [{route, url, provenance, note}, ...] cheapest first
//   Recover.parseWaybackAvailable(jsonTextOrObject)
//     -> {url, timestamp} | null
//   Recover.validate(body, route, targetUrl, {format: 'html'|'text', title})
//     -> null when the body looks like real content, else a rejection reason
//   Recover.snapshotTimestamp('https://web.archive.org/web/20240101.../...')
//     -> '20240101...' | null

var Recover = (function () {
  'use strict';

  var ARCHIVE_TODAY_HOSTS = ['archive.ph', 'archive.md', 'archive.li', 'archive.is'];

  // Titles that mean "this is not the page you asked for".
  var INTERSTITIAL_TITLES = [
    'just a moment',
    'redirecting',
    'google search',
    'attention required',
    'access denied',
    'are you a robot',
    'one more step',
  ];

  // Below these floors a raw HTML body is a stub or an error page.
  var MIN_BODY_BYTES = { wayback: 3072, archive_today: 3072, jina: 512 };
  // web_extract returns cleaned markdown, which is several times smaller than
  // the HTML it came from; the HTML floors would reject real articles.
  var MIN_TEXT_BYTES = { wayback: 600, archive_today: 600, jina: 300 };

  var REDIRECT_STUB_RE = /http-equiv=["']?refresh|window\.location|location\.replace/i;
  var TITLE_RE = /<title[^>]*>([\s\S]*?)<\/title>/i;
  var HEADING_RE = /^\s{0,3}#{1,2}\s+(.+)$/m;

  function byteLength(text) {
    return new TextEncoder().encode(String(text || '')).length;
  }

  function hostOf(url) {
    var m = /^[a-z][a-z0-9+.-]*:\/\/([^/?#:]+)/i.exec(String(url || ''));
    return m ? m[1].toLowerCase() : '';
  }

  function pageTitle(body, format, explicitTitle) {
    if (explicitTitle) return String(explicitTitle).replace(/\s+/g, ' ').trim().toLowerCase();
    var head = String(body || '').slice(0, 65536);
    var m = format === 'text' ? HEADING_RE.exec(head) : TITLE_RE.exec(head);
    return m ? m[1].replace(/\s+/g, ' ').trim().toLowerCase() : '';
  }

  function routeKey(route) {
    var r = String(route || '');
    if (r.indexOf('archive_today') === 0) return 'archive_today';
    if (r.indexOf('jina') === 0) return 'jina';
    return r || 'wayback';
  }

  // Return a rejection reason, or null if the body looks like real content.
  function validate(body, route, targetUrl, opts) {
    opts = opts || {};
    var format = opts.format === 'text' ? 'text' : 'html';
    var key = routeKey(route);
    var floors = format === 'text' ? MIN_TEXT_BYTES : MIN_BODY_BYTES;
    var floor = floors[key] || floors.wayback;
    var size = byteLength(body);
    if (size < floor) return 'body_too_small:' + size + '<' + floor;
    var title = pageTitle(body, format, opts.title);
    for (var i = 0; i < INTERSTITIAL_TITLES.length; i++) {
      if (title.indexOf(INTERSTITIAL_TITLES[i]) >= 0) {
        return "interstitial_title:'" + INTERSTITIAL_TITLES[i] + "'";
      }
    }
    // Redirect stub: small page whose only job is bouncing back to the
    // original (blocked) host — the classic AMP-cache failure mode.
    if (size < 8192 && REDIRECT_STUB_RE.test(String(body))) {
      var targetHost = hostOf(targetUrl);
      if (targetHost && String(body).toLowerCase().indexOf(targetHost) >= 0) {
        return 'redirect_stub_to_origin';
      }
    }
    return null;
  }

  function snapshotTimestamp(url) {
    var m = /\/web\/(\d{14})/.exec(String(url || ''));
    return m ? m[1] : null;
  }

  // Parse the archive.org "available" API answer.
  function parseWaybackAvailable(payload) {
    var data = payload;
    if (typeof payload === 'string') {
      try {
        data = JSON.parse(payload);
      } catch (e) {
        return null;
      }
    }
    var closest = (data && data.archived_snapshots && data.archived_snapshots.closest) || {};
    if (!closest.available || !closest.url) return null;
    return {
      url: String(closest.url).replace('http://web.archive.org', 'https://web.archive.org'),
      timestamp: closest.timestamp || snapshotTimestamp(closest.url),
    };
  }

  function origin(url) {
    var m = /^([a-z][a-z0-9+.-]*:\/\/[^/?#]+)/i.exec(String(url || ''));
    return m ? m[1] : '';
  }

  // Ordered candidate URLs, cheapest first.
  function ladder(url) {
    var enc = encodeURIComponent(url);
    var steps = [
      {
        route: 'wayback_discovery',
        url: 'https://archive.org/wayback/available?url=' + enc,
        provenance: 'snapshot',
        note: 'JSON; pass to parseWaybackAvailable, then fetch its url',
      },
      {
        route: 'wayback',
        url: 'https://web.archive.org/web/2/' + url,
        provenance: 'snapshot',
        note: 'redirects to the newest snapshot when discovery is rate-limited',
      },
      {
        route: 'wayback_cdx',
        url: 'https://web.archive.org/cdx/search/cdx?url=' + enc + '&output=json&limit=10',
        provenance: 'snapshot',
        note: 'lists snapshots; 503 under load means fall back, do not retry-hammer',
      },
    ];
    ARCHIVE_TODAY_HOSTS.forEach(function (host) {
      steps.push({
        route: 'archive_today:' + host,
        url: 'https://' + host + '/newest/' + url,
        provenance: 'snapshot',
        note: 'rotate hosts on 429; validate the body, not the status',
      });
    });
    var base = origin(url);
    if (base) {
      ['/feed', '/rss', '/atom.xml', '/sitemap.xml'].forEach(function (p) {
        steps.push({
          route: 'api_pivot',
          url: base + p,
          provenance: 'live',
          note: 'feeds and sitemaps are rarely behind the WAF',
        });
      });
      if (!/\.json($|\?)/.test(url)) {
        steps.push({
          route: 'api_pivot',
          url: url.replace(/[?#].*$/, '').replace(/\/+$/, '') + '.json',
          provenance: 'live',
          note: 'some sites serve a JSON variant of the page',
        });
      }
    }
    steps.push({
      route: 'browser',
      url: url,
      provenance: 'live',
      note: 'browser_navigate as the last, most expensive resort',
    });
    return steps;
  }

  return {
    ARCHIVE_TODAY_HOSTS: ARCHIVE_TODAY_HOSTS,
    INTERSTITIAL_TITLES: INTERSTITIAL_TITLES,
    ladder: ladder,
    validate: validate,
    parseWaybackAvailable: parseWaybackAvailable,
    snapshotTimestamp: snapshotTimestamp,
  };
})();
