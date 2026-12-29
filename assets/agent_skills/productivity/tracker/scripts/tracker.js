// Personal tracker helpers: CSV logs under /home/trackers/<category>.csv.
//
// Written for UnboundChat's network-free execute_code sandbox (no imports).
// Load with skill_view(name='tracker', file_path='scripts/tracker.js') and put
// the source at the top of the execute_code call. File access goes through
// tools.read_file / tools.write_file unless opts.io = {read, write} is given.
//
//   await Tracker.append('expenses', {date: '2026-09-27', amount: 12.5, ...})
//   await Tracker.append('expenses', [{...}, {...}])     // several at once
//   const rows = await Tracker.load('expenses')          // [{...}]
//   Tracker.between(rows, '2026-09-01', '2026-09-30')    // inclusive dates
//   Tracker.summarize(rows, {by: 'month', value: 'amount', group: 'category'})
//   Tracker.streak(rows, {habit: 'meditation'})          // {current, longest}
//   Tracker.markdown(summaryRows)
//
// Header contracts for the standard categories live in Tracker.HEADERS and in
// the skill's templates/. Unknown categories take their header from the first
// record appended.

var Tracker = (function () {
  'use strict';

  var ROOT = '/home/trackers/';
  var HEADERS = {
    expenses: ['date', 'amount', 'currency', 'category', 'merchant', 'note'],
    meals: ['date', 'time', 'meal', 'food', 'quantity', 'unit', 'calories', 'protein_g', 'note'],
    habits: ['date', 'habit', 'done', 'value', 'unit', 'note'],
    workouts: ['date', 'activity', 'duration_min', 'distance_km', 'sets', 'reps', 'weight_kg', 'note'],
    mood: ['date', 'time', 'mood_1_5', 'energy_1_5', 'note'],
    weight: ['date', 'time', 'weight', 'unit', 'note'],
  };

  function pathFor(category) {
    var c = String(category).trim().toLowerCase().replace(/[^a-z0-9_-]+/g, '-');
    if (!c) throw new Error('category is required');
    return ROOT + c + '.csv';
  }

  function stripGutters(result) {
    if (result === null || result === undefined) return null;
    var text = result;
    if (typeof result === 'object') {
      if (result.error) {
        if (/not found|no such file|does not exist/i.test(String(result.error))) return null;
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
      text = lines.map(function (l) {
        return l.replace(gutter, '');
      }).join('\n');
    }
    return text.replace(/^﻿/, '');
  }

  function toolsIo() {
    if (typeof tools === 'undefined') throw new Error('no tools bridge: pass opts.io');
    return {
      read: async function (path) {
        var chunks = [];
        var offset = null;
        for (var page = 0; page < 200; page++) {
          var result;
          try {
            result = await tools.read_file(offset ? { path: path, offset: offset } : { path: path });
          } catch (e) {
            if (/not found|no such file|does not exist/i.test(String(e && e.message))) return null;
            throw e;
          }
          var text = stripGutters(result);
          if (text === null) return page === 0 ? null : chunks.join('\n');
          chunks.push(text);
          offset = result && typeof result === 'object' ? result.next_offset : null;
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

  function parse(text) {
    var rows = [];
    var row = [];
    var field = '';
    var inQuote = false;
    text = String(text || '');
    for (var i = 0; i < text.length; i++) {
      var c = text[i];
      if (inQuote) {
        if (c === '"') {
          if (text[i + 1] === '"') {
            field += '"';
            i++;
          } else {
            inQuote = false;
          }
        } else {
          field += c;
        }
      } else if (c === '"') {
        inQuote = true;
      } else if (c === ',') {
        row.push(field);
        field = '';
      } else if (c === '\n' || c === '\r') {
        if (c === '\r' && text[i + 1] === '\n') i++;
        row.push(field);
        rows.push(row);
        row = [];
        field = '';
      } else {
        field += c;
      }
    }
    if (field !== '' || row.length) {
      row.push(field);
      rows.push(row);
    }
    rows = rows.filter(function (r) {
      return !(r.length === 1 && r[0] === '');
    });
    if (!rows.length) return { header: [], rows: [] };
    var header = rows[0].map(function (h) {
      return h.trim();
    });
    return {
      header: header,
      rows: rows.slice(1).map(function (r) {
        var o = {};
        header.forEach(function (h, j) {
          o[h] = r[j] === undefined ? '' : r[j];
        });
        return o;
      }),
    };
  }

  function field(v) {
    var s = v === null || v === undefined ? '' : String(v);
    return /[",\r\n]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
  }

  function line(header, record) {
    return header.map(function (h) {
      return field(record[h]);
    }).join(',');
  }

  function today() {
    var d = new Date();
    var p = function (n) {
      return (n < 10 ? '0' : '') + n;
    };
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
  }

  function checkDate(v) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(String(v))) {
      throw new Error('date must be YYYY-MM-DD, got ' + JSON.stringify(v));
    }
  }

  // Append one or more records; creates the file with its header. Unknown
  // fields are rejected so a typo cannot create a silent new column.
  async function append(category, records, opts) {
    opts = opts || {};
    var io = opts.io || toolsIo();
    var path = pathFor(category);
    var list = Array.isArray(records) ? records : [records];
    if (!list.length) return 0;
    var existing = await io.read(path);
    var parsed = existing ? parse(existing) : { header: [], rows: [] };
    var key = String(category).toLowerCase();
    var header = parsed.header.length ? parsed.header :
      HEADERS[key] || Object.keys(list[0]);
    if (header.indexOf('date') < 0) header = ['date'].concat(header);
    list.forEach(function (r) {
      if (!r.date) r.date = today();
      checkDate(r.date);
      Object.keys(r).forEach(function (k) {
        if (header.indexOf(k) < 0) {
          throw new Error('unknown field "' + k + '" for ' + path + '; header is ' +
            header.join(','));
        }
      });
    });
    var body = existing && parsed.header.length
      ? existing.replace(/\s*$/, '\n')
      : header.join(',') + '\n';
    body += list.map(function (r) {
      return line(header, r);
    }).join('\n') + '\n';
    await io.write(path, body);
    console.log('logged ' + list.length + ' row(s) to ' + path + ' (' +
      (parsed.rows.length + list.length) + ' total)');
    return parsed.rows.length + list.length;
  }

  async function load(category, opts) {
    opts = opts || {};
    var io = opts.io || toolsIo();
    var text = await io.read(pathFor(category));
    return text ? parse(text).rows : [];
  }

  function between(rows, from, to) {
    return rows.filter(function (r) {
      return (!from || r.date >= from) && (!to || r.date <= to);
    });
  }

  function num(v) {
    if (v === null || v === undefined || String(v).trim() === '') return null;
    var n = Number(String(v).replace(',', '.'));
    return isFinite(n) ? n : null;
  }

  // ISO week key (YYYY-Www) for a YYYY-MM-DD date.
  function isoWeek(date) {
    var d = new Date(date + 'T00:00:00Z');
    var day = d.getUTCDay() || 7;
    d.setUTCDate(d.getUTCDate() + 4 - day);
    var yearStart = new Date(Date.UTC(d.getUTCFullYear(), 0, 1));
    var week = Math.ceil(((d - yearStart) / 86400000 + 1) / 7);
    return d.getUTCFullYear() + '-W' + (week < 10 ? '0' : '') + week;
  }

  function periodKey(date, by) {
    if (by === 'day') return date;
    if (by === 'week') return isoWeek(date);
    if (by === 'month') return date.slice(0, 7);
    if (by === 'year') return date.slice(0, 4);
    return 'all';
  }

  // summarize(rows, {by: 'day'|'week'|'month'|'year'|'all', value: 'amount',
  //                  group: 'category'}) -> [{period, group, count, sum, mean, min, max}]
  function summarize(rows, opts) {
    opts = opts || {};
    var by = opts.by || 'month';
    var buckets = {};
    var order = [];
    rows.forEach(function (r) {
      var k = periodKey(r.date, by) + '\u0000' + (opts.group ? r[opts.group] : '');
      if (!buckets[k]) {
        buckets[k] = [];
        order.push(k);
      }
      buckets[k].push(r);
    });
    order.sort();
    return order.map(function (k) {
      var parts = k.split('\u0000');
      var members = buckets[k];
      var out = { period: parts[0] };
      if (opts.group) out[opts.group] = parts[1];
      out.count = members.length;
      if (opts.value) {
        var vals = members.map(function (m) {
          return num(m[opts.value]);
        }).filter(function (n) {
          return n !== null;
        });
        var sum = vals.reduce(function (a, b) {
          return a + b;
        }, 0);
        out.sum = Math.round(sum * 100) / 100;
        out.mean = vals.length ? Math.round((sum / vals.length) * 100) / 100 : null;
        out.min = vals.length ? Math.min.apply(null, vals) : null;
        out.max = vals.length ? Math.max.apply(null, vals) : null;
      }
      return out;
    });
  }

  // Consecutive days a habit was done (done = yes/true/1/x or a value).
  function streak(rows, opts) {
    opts = opts || {};
    var today0 = opts.today || today();
    var days = {};
    rows.forEach(function (r) {
      if (opts.habit && String(r.habit).toLowerCase() !== String(opts.habit).toLowerCase()) return;
      var done = /^(y|yes|true|1|x|done)$/i.test(String(r.done || '').trim()) ||
        (r.done === undefined && num(r.value) !== null);
      if (done) days[r.date] = true;
    });
    var sorted = Object.keys(days).sort();
    var longest = 0;
    var run = 0;
    var prev = null;
    sorted.forEach(function (d) {
      var next = prev ? new Date(Date.parse(prev + 'T00:00:00Z') + 86400000).toISOString().slice(0, 10) : null;
      run = prev && d === next ? run + 1 : 1;
      if (run > longest) longest = run;
      prev = d;
    });
    var current = 0;
    var cursor = today0;
    if (!days[cursor]) {
      cursor = new Date(Date.parse(cursor + 'T00:00:00Z') - 86400000).toISOString().slice(0, 10);
    }
    while (days[cursor]) {
      current++;
      cursor = new Date(Date.parse(cursor + 'T00:00:00Z') - 86400000).toISOString().slice(0, 10);
    }
    return { current: current, longest: longest, daysLogged: sorted.length };
  }

  function markdown(rows) {
    if (!rows.length) return '(no rows)';
    var cols = Object.keys(rows[0]);
    return ['| ' + cols.join(' | ') + ' |', '|' + cols.map(function () {
      return ' --- ';
    }).join('|') + '|'].concat(rows.map(function (r) {
      return '| ' + cols.map(function (c) {
        return r[c] === null || r[c] === undefined ? '' : String(r[c]).replace(/\|/g, '\\|');
      }).join(' | ') + ' |';
    })).join('\n');
  }

  return {
    ROOT: ROOT,
    HEADERS: HEADERS,
    pathFor: pathFor,
    parse: parse,
    append: append,
    load: load,
    between: between,
    summarize: summarize,
    streak: streak,
    isoWeek: isoWeek,
    markdown: markdown,
  };
})();
