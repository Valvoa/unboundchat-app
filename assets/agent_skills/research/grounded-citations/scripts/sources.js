// Citation ledger for grounded answers and documents.
//
// JavaScript port of hermes-agent@6f7a7991
// skills/research/grounded-citations/scripts/sources.py (MIT, Nous Research),
// adapted for UnboundChat's network-free execute_code sandbox.
//
// Owns the `url -> [n]` mapping used by the grounded-citations skill. Ids are
// assigned at retrieval time and never change, so a draft's [3] always
// resolves to the same page. The model only ever emits integers the ledger
// handed it, which is what makes the citations verifiable.
//
// Load it with skill_view(name='grounded-citations',
// file_path='scripts/sources.js'), put the source at the top of an
// execute_code call, then call the Sources.* functions below. Every command
// prints what the Python CLI printed and returns a value.
//
//   await Sources.reset()                                  // clean ledger
//   await Sources.add(['https://a.example'], {title: 'A'}) // prints [1] ...
//   await Sources.ingest(webSearchResult)                  // any JSON shape
//   await Sources.quote(1, 'exact words', {fromFile: '/chat/page1.md'})
//   await Sources.list()
//   await Sources.render({citedIn: '/chat/report.md'})
//   await Sources.render({replaceIn: '/chat/report.md', style: 'evidence'})
//   await Sources.verify('/chat/report.md', {minCoverage: 0.5})
//
// Ledger path (first wins): opts.ledger, Sources.defaultLedger
// ('/chat/.citations/ledger.json'). File access goes through the tools
// bridge (tools.read_file / tools.write_file) unless opts.io supplies
// {read(path) -> text|null, write(path, text)}.

var Sources = (function () {
  'use strict';

  var SCHEMA_VERSION = 1;
  var DEFAULT_LEDGER = '/chat/.citations/ledger.json';

  // A citation marker in prose: [12]. Markdown links ([text](url)) and
  // reference-style labels are excluded by requiring digits only and no
  // following "(" or ":".
  var CITE_RE = /\[(\d{1,4})\](?![(:])/g;
  var SOURCES_HEADER_RE =
    /^\s*(?:#{1,6}\s*)?(?:\*\*)?sources:?(?:\*\*)?\s*$/i;
  var SOURCE_LINE_RE = /^\s*\[(\d{1,4})\]\s*[-–:]?\s*(\S+)/;
  var URL_IN_TEXT_RE = /https?:\/\/[^\s"'<>)\]}]+/;
  var FENCE_RE = /^\s*(?:```|~~~)/;
  // Explicit declaration that a claim comes from model knowledge.
  var UNVERIFIED_RE = /\[unverified\]/i;
  // Markdown artifacts that retrieval tools inject into otherwise-identical
  // prose: inline links collapse to their label; emphasis/code markers and
  // backslash escapes are dropped.
  var MD_LINK_RE = /\[([^\]]*)\]\((?:[^()\s]|\([^()]*\))*\)/g;
  var MD_NOISE_RE = /[*_`~]|\\(?=[^\p{L}\p{N}_\s])/gu;

  function today() {
    return new Date().toISOString().slice(0, 10);
  }

  function splitLines(text) {
    if (!text) return [];
    var lines = String(text).split(/\r\n|\r|\n/);
    if (lines.length && lines[lines.length - 1] === '') lines.pop();
    return lines;
  }

  function words(text) {
    return String(text || '').split(/\s+/).filter(Boolean);
  }

  function pct(x) {
    return Math.round(x * 100) + '%';
  }

  function citesIn(text) {
    var out = [];
    var re = new RegExp(CITE_RE.source, 'g');
    var m;
    while ((m = re.exec(text)) !== null) out.push(parseInt(m[1], 10));
    return out;
  }

  function hasCite(text) {
    return new RegExp(CITE_RE.source).test(text);
  }

  // ------------------------------------------------------------------ core

  // Canonicalize a URL for ledger identity: strip the fragment and a
  // trailing slash so /page, /page/ and /page#section are one source. Query
  // strings are significant and are kept.
  function normalizeUrl(url) {
    var u = String(url || '').trim();
    var hash = u.indexOf('#');
    if (hash >= 0) u = u.slice(0, hash);
    var stripped = u.replace(/\/+$/, '');
    return stripped || u;
  }

  function emptyLedger() {
    return { version: SCHEMA_VERSION, sources: [] };
  }

  function checkLedger(data, path) {
    if (!data || typeof data !== 'object' || !Array.isArray(data.sources)) {
      throw new Error(
        'error: ledger at ' + path + ' has an unexpected shape; run reset'
      );
    }
    return data;
  }

  // Register urls in `data`, returning {entries, changed}.
  function addToLedger(data, urls, title, accessed) {
    var clean = (urls || [])
      .map(function (u) {
        return String(u).trim();
      })
      .filter(Boolean);
    var sources = data.sources;
    var index = {};
    sources.forEach(function (s) {
      index[s.url] = s;
    });
    var out = [];
    var changed = false;
    clean.forEach(function (raw) {
      var key = normalizeUrl(raw);
      var existing = index[key];
      if (existing) {
        if (title && !existing.title) {
          existing.title = title;
          changed = true;
        }
        out.push(existing);
        return;
      }
      var entry = {
        id: sources.length + 1,
        url: key,
        title: String(title || '').trim(),
        accessed: accessed || today(),
      };
      sources.push(entry);
      index[key] = entry;
      out.push(entry);
      changed = true;
    });
    return { entries: out, changed: changed };
  }

  // Walk arbitrary JSON tool output collecting [url, title] pairs in
  // document order, deduped. Handles web_search, web_extract and any nesting.
  function urlsFromJson(payload) {
    var found = [];
    var seen = {};
    function walk(node) {
      if (Array.isArray(node)) {
        node.forEach(walk);
        return;
      }
      if (node && typeof node === 'object') {
        var url = node.url || node.link || node.source_url;
        if (typeof url === 'string' && /^https?:\/\//.test(url)) {
          var key = normalizeUrl(url);
          if (!seen[key]) {
            seen[key] = true;
            var rawTitle = node.title || node.name || '';
            found.push([url, typeof rawTitle === 'string' ? rawTitle : '']);
          }
        }
        Object.keys(node).forEach(function (k) {
          walk(node[k]);
        });
      }
    }
    walk(payload);
    return found;
  }

  function normalizeWs(text) {
    return words(text).join(' ');
  }

  // Whitespace-, case- and markdown-insensitive comparison key.
  function matchKey(text) {
    var collapsed = String(text || '').replace(MD_LINK_RE, '$1');
    return normalizeWs(collapsed.replace(MD_NOISE_RE, '')).toLowerCase();
  }

  // True when `quote` appears verbatim in `evidence`, ignoring whitespace,
  // case and markdown markup on either side.
  function quoteInEvidence(quote, evidence) {
    var q = matchKey(quote);
    return q.length > 0 && matchKey(evidence).indexOf(q) >= 0;
  }

  function attachQuoteToLedger(data, sourceId, quote, evidence) {
    quote = String(quote || '').trim();
    if (words(quote).length < 3) {
      throw new Error(
        'error: quote too short — use at least 3 words of verbatim text'
      );
    }
    if (!quoteInEvidence(quote, evidence)) {
      throw new Error(
        'error: quote not found verbatim in the evidence text — copy ' +
          'the exact wording from the fetched page, do not paraphrase'
      );
    }
    var entry = data.sources.filter(function (s) {
      return s.id === sourceId;
    })[0];
    if (!entry) throw new Error('error: no source [' + sourceId + '] in the ledger');
    entry.quotes = entry.quotes || [];
    var norm = matchKey(quote);
    var dup = entry.quotes.some(function (q) {
      return matchKey(q.text || '') === norm;
    });
    if (!dup) entry.quotes.push({ text: quote, added: today() });
    return { entry: entry, changed: !dup };
  }

  function renderSources(sources, style, only) {
    style = style || 'markdown';
    var picked = sources
      .filter(function (s) {
        return !only || only.has(s.id);
      })
      .slice()
      .sort(function (a, b) {
        return a.id - b.id;
      });
    if (!picked.length) return '';
    var lines = [];
    if (style === 'bibtex') {
      picked.forEach(function (s) {
        lines.push(
          '@misc{source' + s.id + ',\n  title = {' + (s.title || s.url) +
            '},\n  howpublished = {\\url{' + s.url + '}},\n  note = {Accessed ' +
            (s.accessed || '') + '}\n}'
        );
      });
      return lines.join('\n');
    }
    if (style === 'footnotes') {
      picked.forEach(function (s) {
        lines.push('[^' + s.id + ']: ' + s.url + (s.title ? ' — ' + s.title : ''));
      });
      return lines.join('\n');
    }
    lines.push(style === 'plain' ? 'Sources:' : '## Sources');
    if (style !== 'plain') lines.push('');
    picked.forEach(function (s) {
      lines.push('[' + s.id + '] ' + s.url + (s.title ? ' — ' + s.title : ''));
      if (style === 'evidence') {
        (s.quotes || []).forEach(function (q) {
          lines.push('    > "' + (q.text || '') + '"');
        });
      }
    });
    return lines.join('\n');
  }

  function lastSourcesHeader(lines) {
    var idx = -1;
    lines.forEach(function (line, i) {
      if (SOURCES_HEADER_RE.test(line)) idx = i;
    });
    return idx;
  }

  // Split a draft into {prose, listed}: the Sources block is everything
  // after the last Sources header; fenced code is dropped from prose.
  function splitDraft(text) {
    var lines = splitLines(text);
    var headerIdx = lastSourcesHeader(lines);
    var listed = {};
    var bodyLines = lines;
    if (headerIdx >= 0) {
      lines.slice(headerIdx + 1).forEach(function (line) {
        var m = SOURCE_LINE_RE.exec(line);
        if (m) {
          var urlMatch = URL_IN_TEXT_RE.exec(line);
          listed[parseInt(m[1], 10)] = urlMatch ? urlMatch[0] : m[2];
        }
      });
      bodyLines = lines.slice(0, headerIdx);
    }
    var prose = [];
    var inFence = false;
    bodyLines.forEach(function (line) {
      if (FENCE_RE.test(line)) {
        inFence = !inFence;
        return;
      }
      if (!inFence) prose.push(line);
    });
    return { prose: prose.join('\n'), listed: listed };
  }

  // The draft without its trailing Sources block, so replaceIn is idempotent.
  function stripSourcesBlock(text) {
    var lines = splitLines(text);
    var headerIdx = lastSourcesHeader(lines);
    if (headerIdx < 0) return text;
    return lines.slice(0, headerIdx).join('\n');
  }

  // Rough sentence split over prose lines, skipping headings and tables.
  function sentences(prose) {
    var out = [];
    splitLines(prose).forEach(function (line) {
      var stripped = line.trim();
      if (!stripped || stripped[0] === '#' || stripped[0] === '|') return;
      if (stripped[0] === '>') stripped = stripped.replace(/^[> ]+/, '').trim();
      stripped
        .replace(/([.!?])\s+/g, '$1\u0000')
        .split('\u0000')
        .forEach(function (part) {
          part = part.trim();
          if (words(part).length >= 4) out.push(part);
        });
    });
    return out;
  }

  function idList(ids) {
    return ids
      .map(function (i) {
        return '[' + i + ']';
      })
      .join(', ');
  }

  function sortedNums(values) {
    return values.slice().sort(function (a, b) {
      return a - b;
    });
  }

  // Check draft text against ledger sources. Returns {code, errors, warnings}.
  function verifyText(text, sources, opts) {
    opts = opts || {};
    var split = splitDraft(text);
    var prose = split.prose;
    var listed = split.listed;
    var listedIds = Object.keys(listed).map(Number);
    var byId = {};
    sources.forEach(function (s) {
      byId[s.id] = s;
    });
    var errors = [];
    var warnings = [];

    var citedSet = new Set(citesIn(prose));
    var cited = sortedNums(Array.from(citedSet));

    var unknown = cited.filter(function (i) {
      return !byId[i];
    });
    if (unknown.length) {
      errors.push(
        'citations not in the ledger (hallucinated or renumbered): ' + idList(unknown)
      );
    }
    if (cited.length && !listedIds.length) {
      errors.push(
        'draft cites sources but has no `Sources:` block — run render with citedIn'
      );
    }
    if (listedIds.length) {
      var missing = cited.filter(function (i) {
        return listed[i] === undefined;
      });
      if (missing.length) {
        errors.push('cited but absent from the Sources block: ' + idList(missing));
      }
    }
    sortedNums(listedIds).forEach(function (sid) {
      var entry = byId[sid];
      if (!entry) {
        errors.push('Sources block lists [' + sid + '], which is not in the ledger');
        return;
      }
      if (normalizeUrl(listed[sid]) !== entry.url) {
        errors.push(
          'Sources block URL for [' + sid + '] does not match the ledger (block: ' +
            listed[sid] + ' / ledger: ' + entry.url + ') — re-run render'
        );
      }
    });
    var extra = sortedNums(listedIds).filter(function (i) {
      return !citedSet.has(i);
    });
    if (extra.length) {
      warnings.push('listed in Sources but never cited inline: ' + idList(extra));
    }
    var uncited = sortedNums(Object.keys(byId).map(Number)).filter(function (i) {
      return !citedSet.has(i);
    });
    if (uncited.length) {
      warnings.push(
        'registered in the ledger but not cited in this draft: ' + idList(uncited)
      );
    }

    var sents = sentences(prose);
    var citedSentences = sents.filter(hasCite);
    var unverifiedSentences = sents.filter(function (s) {
      return UNVERIFIED_RE.test(s);
    });
    var covered = sents.filter(function (s) {
      return hasCite(s) || UNVERIFIED_RE.test(s);
    });
    var coverage = sents.length ? covered.length / sents.length : 0;
    var minCoverage = opts.minCoverage;
    if (minCoverage !== undefined && minCoverage !== null && sents.length &&
        coverage < minCoverage) {
      errors.push(
        'citation coverage ' + pct(coverage) + ' is below the required ' +
          pct(minCoverage) + ' (' + covered.length + '/' + sents.length +
          ' sentences cited or marked [unverified])'
      );
    }
    if (opts.evidence) {
      var unevidenced = cited.filter(function (i) {
        return byId[i] && !(byId[i].quotes && byId[i].quotes.length);
      });
      if (unevidenced.length) {
        errors.push(
          'cited sources carry no verbatim evidence quote (run quote with the ' +
            'fetched page text): ' + idList(unevidenced)
        );
      }
    }
    var overCited = sents.filter(function (s) {
      return citesIn(s).length > 3;
    });
    if (overCited.length) {
      warnings.push(overCited.length + ' sentence(s) carry more than 3 citations');
    }

    var code = errors.length ? 1 : opts.strict && warnings.length ? 1 : 0;
    var quoted = sources.filter(function (s) {
      return s.quotes && s.quotes.length;
    }).length;
    warnings.unshift(
      'stats: ' + sents.length + ' prose sentence(s), ' + covered.length +
        ' with declared provenance (' + pct(coverage) + ') — ' +
        citedSentences.length + ' cited, ' + unverifiedSentences.length +
        ' marked [unverified] (a sentence may be both); ' + cited.length +
        ' distinct source(s) cited, ' + Object.keys(byId).length +
        ' in ledger (' + quoted + ' with evidence quotes)'
    );
    return { code: code, errors: errors, warnings: warnings };
  }

  // "1,3,5-7" -> Set{1,3,5,6,7}; arrays of numbers are accepted too.
  function parseOnly(spec) {
    if (spec === undefined || spec === null || spec === '') return null;
    if (Array.isArray(spec)) return new Set(spec.map(Number));
    var out = new Set();
    String(spec)
      .replace(/ /g, '')
      .split(',')
      .forEach(function (chunk) {
        if (!chunk) return;
        var dash = chunk.indexOf('-');
        if (dash > 0) {
          var lo = parseInt(chunk.slice(0, dash), 10);
          var hi = parseInt(chunk.slice(dash + 1), 10);
          for (var i = lo; i <= hi; i++) out.add(i);
        } else {
          out.add(parseInt(chunk, 10));
        }
      });
    return out;
  }

  // -------------------------------------------------------------------- io

  // Accept whatever the read_file bridge returns: a string, or an object with
  // content/text. Strips "N|" line-number gutters when every line has one.
  function readResultText(result) {
    if (result === null || result === undefined) return null;
    var text = result;
    if (typeof result === 'object') {
      if (result.error) {
        if (/not found|no such file|does not exist/i.test(String(result.error))) {
          return null;
        }
        throw new Error('read_file failed: ' + result.error);
      }
      text = result.content !== undefined ? result.content : result.text;
    }
    text = String(text === undefined ? '' : text);
    var lines = text.split('\n');
    var gutter = /^\d+\|/;
    var nonEmpty = lines.filter(function (l) {
      return l.length > 0;
    });
    if (nonEmpty.length && nonEmpty.every(function (l) {
      return gutter.test(l);
    })) {
      text = lines
        .map(function (l) {
          return l.replace(gutter, '');
        })
        .join('\n');
    }
    return text;
  }

  function nextOffset(result) {
    if (result && typeof result === 'object') {
      return result.next_offset || null;
    }
    return null;
  }

  function toolsIo() {
    if (typeof tools === 'undefined') {
      throw new Error('no tools bridge in this sandbox: pass opts.io');
    }
    return {
      read: async function (path) {
        var chunks = [];
        var offset = null;
        for (var page = 0; page < 50; page++) {
          var args = offset ? { path: path, offset: offset } : { path: path };
          var result;
          try {
            result = await tools.read_file(args);
          } catch (e) {
            if (/not found|no such file|does not exist/i.test(String(e && e.message))) {
              return null;
            }
            throw e;
          }
          var text = readResultText(result);
          if (text === null) return page === 0 ? null : chunks.join('\n');
          chunks.push(text);
          offset = nextOffset(result);
          if (!offset) break;
        }
        return chunks.join('\n');
      },
      write: async function (path, text) {
        var result = await tools.write_file({ path: path, content: text });
        if (result && typeof result === 'object' && result.error) {
          throw new Error('write_file failed: ' + result.error);
        }
        return result;
      },
    };
  }

  function ioFor(opts) {
    return (opts && opts.io) || toolsIo();
  }

  function ledgerPath(opts) {
    return (opts && opts.ledger) || api.defaultLedger;
  }

  async function load(opts) {
    var path = ledgerPath(opts);
    var raw = await ioFor(opts).read(path);
    if (raw === null || raw === undefined || !String(raw).trim()) return emptyLedger();
    var data;
    try {
      data = JSON.parse(raw);
    } catch (e) {
      throw new Error(
        'error: ledger at ' + path + ' is unreadable (' + e.message +
          '); run reset to start over'
      );
    }
    return checkLedger(data, path);
  }

  async function save(data, opts) {
    await ioFor(opts).write(ledgerPath(opts), JSON.stringify(data, null, 2) + '\n');
  }

  async function readDraft(pathOrText, opts) {
    if (opts && opts.text !== undefined) return String(opts.text);
    var text = await ioFor(opts).read(pathOrText);
    if (text === null) throw new Error('error: no such draft: ' + pathOrText);
    return text;
  }

  // -------------------------------------------------------------- commands

  var api = {
    defaultLedger: DEFAULT_LEDGER,

    reset: async function (opts) {
      await save(emptyLedger(), opts);
      console.log('ledger reset: ' + ledgerPath(opts));
      return true;
    },

    // add(url | [urls], {title, accessed, json, ledger, io})
    add: async function (urls, opts) {
      opts = opts || {};
      var list = Array.isArray(urls) ? urls : [urls];
      var title = list.length === 1 ? opts.title : null;
      var data = await load(opts);
      var res = addToLedger(data, list, title, opts.accessed);
      if (res.changed) await save(data, opts);
      if (opts.json) {
        console.log(JSON.stringify(res.entries, null, 2));
      } else {
        res.entries.forEach(function (e) {
          console.log('[' + e.id + '] ' + e.url);
        });
      }
      return res.entries;
    },

    // ingest(toolResult | jsonString, {ledger, io}): register every url.
    ingest: async function (payload, opts) {
      if (typeof payload === 'string') {
        try {
          payload = JSON.parse(payload);
        } catch (e) {
          throw new Error('error: input is not valid JSON (' + e.message + ')');
        }
      }
      var pairs = urlsFromJson(payload);
      if (!pairs.length) {
        console.log('no urls found in input');
        return [];
      }
      var data = await load(opts);
      var out = [];
      var changed = false;
      pairs.forEach(function (pair) {
        var res = addToLedger(data, [pair[0]], pair[1] || null);
        changed = changed || res.changed;
        var e = res.entries[0];
        out.push(e);
        console.log('[' + e.id + '] ' + e.url);
      });
      if (changed) await save(data, opts);
      return out;
    },

    // quote(id, text, {evidence: pageText} | {fromFile: path}, ledger, io)
    quote: async function (id, text, opts) {
      opts = opts || {};
      var evidence = opts.evidence;
      if (evidence === undefined && opts.fromFile) {
        evidence = await ioFor(opts).read(opts.fromFile);
        if (evidence === null) throw new Error('error: no such file: ' + opts.fromFile);
      }
      if (evidence === undefined) {
        throw new Error('error: pass evidence text or fromFile');
      }
      var data = await load(opts);
      var res = attachQuoteToLedger(data, Number(id), text, evidence);
      if (res.changed) await save(data, opts);
      console.log(
        '[' + res.entry.id + '] evidence attached (' +
          (res.entry.quotes || []).length + ' quote(s))'
      );
      return res.entry;
    },

    list: async function (opts) {
      opts = opts || {};
      var data = await load(opts);
      var sources = data.sources.slice().sort(function (a, b) {
        return a.id - b.id;
      });
      if (opts.json) {
        console.log(JSON.stringify(sources, null, 2));
      } else if (!sources.length) {
        console.log('ledger is empty: ' + ledgerPath(opts));
      } else {
        sources.forEach(function (s) {
          var nq = (s.quotes || []).length;
          console.log(
            '[' + s.id + '] ' + s.url + (s.title ? '  ' + s.title : '') +
              (nq ? '  (' + nq + ' quote' + (nq !== 1 ? 's' : '') + ')' : '')
          );
        });
      }
      return sources;
    },

    // render({style, only, citedIn, replaceIn, ledger, io})
    render: async function (opts) {
      opts = opts || {};
      var data = await load(opts);
      var only = parseOnly(opts.only);
      var draftForIds = opts.replaceIn || opts.citedIn;
      var draft = null;
      if (draftForIds) {
        draft = await readDraft(draftForIds, { io: opts.io });
        var cited = new Set(citesIn(splitDraft(draft).prose));
        only = only === null
          ? cited
          : new Set(Array.from(only).filter(function (i) {
            return cited.has(i);
          }));
      }
      var block = renderSources(data.sources, opts.style, only);
      if (!block) {
        console.log('no sources to render');
        return '';
      }
      if (opts.replaceIn) {
        var body = stripSourcesBlock(draft).replace(/\n+$/, '');
        await ioFor(opts).write(opts.replaceIn, body + '\n\n' + block + '\n');
        console.log('Sources block rewritten in ' + opts.replaceIn);
        return block;
      }
      console.log(block);
      return block;
    },

    // verify(draftPath, {strict, minCoverage, evidence, text, ledger, io})
    verify: async function (draftPath, opts) {
      opts = opts || {};
      var text = await readDraft(draftPath, opts);
      var data = await load(opts);
      var res = verifyText(text, data.sources, opts);
      res.warnings.forEach(function (w) {
        console.log((w.indexOf('stats: ') === 0 ? 'info: ' : 'warn: ') + w);
      });
      res.errors.forEach(function (e) {
        console.log('FAIL: ' + e);
      });
      console.log(res.code === 0 ? 'citations OK' : 'verification failed');
      return res;
    },

    // Pure helpers, exposed for reuse and tests.
    core: {
      normalizeUrl: normalizeUrl,
      addToLedger: addToLedger,
      urlsFromJson: urlsFromJson,
      matchKey: matchKey,
      quoteInEvidence: quoteInEvidence,
      attachQuoteToLedger: attachQuoteToLedger,
      renderSources: renderSources,
      splitDraft: splitDraft,
      stripSourcesBlock: stripSourcesBlock,
      sentences: sentences,
      verifyText: verifyText,
      parseOnly: parseOnly,
      readResultText: readResultText,
    },
  };

  return api;
})();
