// arXiv query builder and Atom parser.
//
// JavaScript port of hermes-agent@6f7a7991
// skills/research/arxiv/scripts/search_arxiv.py (MIT, Nous Research), plus
// the skill's inline BibTeX snippet. execute_code has no network: build the
// URL here, fetch it with web_extract (tools.web_extract inside execute_code
// or a normal tool call), then hand the raw Atom XML back to parse().
//
// Load with skill_view(name='arxiv', file_path='scripts/arxiv.js') and put the
// source at the top of an execute_code call.
//
//   Arxiv.queryUrl({query, author, category, ids, max: 5, sort: 'relevance'})
//   Arxiv.parse(atomXml)   -> {total, entries: [{id, version, title, ...}]}
//   Arxiv.format(parsed)   -> printable text (same layout as the Python CLI)
//   Arxiv.bibtex(entry)    -> @article{...}
//   Arxiv.semanticScholarUrl(kind, arxivId) -> Semantic Scholar API URL

var Arxiv = (function () {
  'use strict';

  var SORT_MAP = { relevance: 'relevance', date: 'submittedDate', updated: 'lastUpdatedDate' };

  function queryUrl(opts) {
    opts = opts || {};
    var params = [];
    if (opts.ids) {
      var ids = Array.isArray(opts.ids) ? opts.ids.join(',') : String(opts.ids);
      params.push(['id_list', ids]);
    } else {
      var parts = [];
      if (opts.query) parts.push('all:' + encodeURIComponent(opts.query));
      if (opts.author) parts.push('au:' + encodeURIComponent(opts.author));
      if (opts.category) parts.push('cat:' + opts.category);
      if (!parts.length) throw new Error('Error: provide query, author, category, or ids');
      params.push(['search_query', parts.join('+AND+')]);
    }
    params.push(['max_results', String(opts.max || 5)]);
    if (opts.start) params.push(['start', String(opts.start)]);
    var sort = opts.sort || 'relevance';
    params.push(['sortBy', SORT_MAP[sort] || sort]);
    params.push(['sortOrder', opts.order || 'descending']);
    return 'https://export.arxiv.org/api/query?' + params.map(function (p) {
      return p[0] + '=' + p[1];
    }).join('&');
  }

  function decodeXml(text) {
    return String(text || '')
      .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
      .replace(/&lt;/g, '<')
      .replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"')
      .replace(/&apos;/g, "'")
      .replace(/&#(\d+);/g, function (_, n) {
        return String.fromCodePoint(parseInt(n, 10));
      })
      .replace(/&#x([0-9a-f]+);/gi, function (_, n) {
        return String.fromCodePoint(parseInt(n, 16));
      })
      .replace(/&amp;/g, '&');
  }

  function tag(block, name) {
    var re = new RegExp('<' + name + '(?:\\s[^>]*)?>([\\s\\S]*?)</' + name + '>');
    var m = re.exec(block);
    return m ? decodeXml(m[1]).trim() : '';
  }

  function allTags(block, name) {
    var re = new RegExp('<' + name + '(?:\\s[^>]*)?>([\\s\\S]*?)</' + name + '>', 'g');
    var out = [];
    var m;
    while ((m = re.exec(block)) !== null) out.push(m[1]);
    return out;
  }

  function attrs(block, name, attr) {
    var re = new RegExp('<' + name + '\\s[^>]*?' + attr + '="([^"]*)"', 'g');
    var out = [];
    var m;
    while ((m = re.exec(block)) !== null) out.push(decodeXml(m[1]));
    return out;
  }

  function oneLine(text) {
    return String(text || '').replace(/\s*\n\s*/g, ' ').trim();
  }

  // Parse an arXiv Atom feed into plain objects.
  function parse(xml) {
    xml = String(xml || '');
    var totalMatch = /<opensearch:totalResults[^>]*>(\d+)<\/opensearch:totalResults>/.exec(xml);
    var entries = allTags(xml, 'entry').map(function (block) {
      var rawId = tag(block, 'id');
      var fullId = rawId.indexOf('/abs/') >= 0 ? rawId.split('/abs/').pop() : rawId;
      var vm = /v(\d+)$/.exec(fullId);
      var baseId = vm ? fullId.slice(0, vm.index) : fullId;
      var primary = attrs(block, 'arxiv:primary_category', 'term')[0] || '';
      var summary = oneLine(tag(block, 'summary'));
      return {
        id: baseId,
        version: vm ? 'v' + vm[1] : '',
        title: oneLine(tag(block, 'title')),
        authors: allTags(block, 'author').map(function (a) {
          return oneLine(tag(a, 'name'));
        }),
        published: tag(block, 'published').slice(0, 10),
        updated: tag(block, 'updated').slice(0, 10),
        summary: summary,
        categories: attrs(block, 'category', 'term'),
        primaryCategory: primary,
        withdrawn: /\b(withdrawn|retracted)\b/i.test(summary),
        absUrl: 'https://arxiv.org/abs/' + baseId,
        pdfUrl: 'https://arxiv.org/pdf/' + baseId,
      };
    });
    return { total: totalMatch ? parseInt(totalMatch[1], 10) : null, entries: entries };
  }

  function format(parsed) {
    if (!parsed.entries.length) return 'No results found.';
    var lines = [];
    if (parsed.total !== null) {
      lines.push('Found ' + parsed.total + ' results (showing ' + parsed.entries.length + ')');
      lines.push('');
    }
    parsed.entries.forEach(function (e, i) {
      var abs = e.summary.length > 300 ? e.summary.slice(0, 300) + '...' : e.summary;
      lines.push((i + 1) + '. ' + e.title + (e.withdrawn ? '  [WITHDRAWN?]' : ''));
      lines.push('   ID: ' + e.id + e.version + ' | Published: ' + e.published +
        ' | Updated: ' + e.updated);
      lines.push('   Authors: ' + e.authors.join(', '));
      lines.push('   Categories: ' + e.categories.join(', '));
      lines.push('   Abstract: ' + abs);
      lines.push('   Links: ' + e.absUrl + ' | ' + e.pdfUrl);
      lines.push('');
    });
    return lines.join('\n');
  }

  function bibtex(e) {
    var year = (e.published || '').slice(0, 4);
    var first = e.authors[0] || 'anon';
    var lastName = first.split(/\s+/).pop();
    var fullId = e.id + (e.version || '');
    return [
      '@article{' + lastName + year + '_' + e.id.replace(/[./]/g, '') + ',',
      '  title     = {' + e.title + '},',
      '  author    = {' + e.authors.join(' and ') + '},',
      '  year      = {' + year + '},',
      '  eprint    = {' + fullId + '},',
      '  archivePrefix = {arXiv},',
      '  primaryClass  = {' + (e.primaryCategory || 'cs.LG') + '},',
      '  url       = {https://arxiv.org/abs/' + fullId + '}',
      '}',
    ].join('\n');
  }

  // kind: 'paper' | 'citations' | 'references'
  function semanticScholarUrl(kind, arxivId, fields, limit) {
    var base = 'https://api.semanticscholar.org/graph/v1/paper/arXiv:' + arxivId;
    var f = fields || (kind === 'paper'
      ? 'title,authors,year,citationCount,influentialCitationCount,abstract'
      : 'title,authors,year,citationCount');
    if (kind === 'paper') return base + '?fields=' + f;
    return base + '/' + kind + '?fields=' + f + '&limit=' + (limit || 10);
  }

  return {
    queryUrl: queryUrl,
    parse: parse,
    format: format,
    bibtex: bibtex,
    semanticScholarUrl: semanticScholarUrl,
  };
})();
