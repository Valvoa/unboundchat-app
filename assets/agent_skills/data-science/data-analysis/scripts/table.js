// Table helpers for data analysis inside execute_code.
//
// Written for UnboundChat's network-free execute_code sandbox (no imports).
// Load with skill_view(name='data-analysis', file_path='scripts/table.js')
// and put the source at the top of the execute_code call.
//
//   const rows = Table.parseCsv(text)            // -> [{col: value, ...}]
//   Table.detectDelimiter(text)                  // ',', ';', '\t' or '|'
//   Table.toNumber('1.234,56')                   // 1234.56 (locale-tolerant)
//   Table.profile(rows)                          // per-column type/nulls/stats
//   Table.groupBy(rows, ['region'], {revenue: 'sum', id: 'count'})
//   Table.markdown(rows, {limit: 20})            // printable table
//   Table.toCsv(rows)                            // RFC 4180 text
//   Table.fromText(readFileResult)               // strips "N|" read_file gutters

var Table = (function () {
  'use strict';

  function fromText(result) {
    var text = result;
    if (result && typeof result === 'object') {
      text = result.content !== undefined ? result.content : result.text;
    }
    text = String(text === undefined || text === null ? '' : text);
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
    return text.replace(/^﻿/, '');
  }

  function detectDelimiter(text) {
    var head = String(text).split(/\r?\n/).slice(0, 5).join('\n');
    var best = ',';
    var bestCount = -1;
    [',', ';', '\t', '|'].forEach(function (d) {
      var inQuote = false;
      var count = 0;
      for (var i = 0; i < head.length; i++) {
        var c = head[i];
        if (c === '"') inQuote = !inQuote;
        else if (c === d && !inQuote) count++;
      }
      if (count > bestCount) {
        best = d;
        bestCount = count;
      }
    });
    return best;
  }

  // RFC 4180 parser: quoted fields, doubled quotes, embedded newlines.
  function parseRows(text, delimiter) {
    text = String(text);
    var d = delimiter || detectDelimiter(text);
    var rows = [];
    var row = [];
    var field = '';
    var inQuote = false;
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
      } else if (c === d) {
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
    return rows.filter(function (r) {
      return !(r.length === 1 && r[0] === '');
    });
  }

  // Header row -> array of objects. Duplicate/blank headers get suffixes.
  function parseCsv(text, opts) {
    opts = opts || {};
    var raw = parseRows(fromText(text), opts.delimiter);
    if (!raw.length) return [];
    var seen = {};
    var header = raw[0].map(function (h, i) {
      var name = String(h).trim() || 'column_' + (i + 1);
      if (seen[name]) {
        seen[name]++;
        name = name + '_' + seen[name];
      } else {
        seen[name] = 1;
      }
      return name;
    });
    return raw.slice(1).map(function (r) {
      var obj = {};
      header.forEach(function (h, i) {
        obj[h] = r[i] === undefined ? '' : r[i];
      });
      return obj;
    });
  }

  // Locale-tolerant number parsing: "1,234.56", "1.234,56", "12,5",
  // "$1,200", "(300)" -> -300, "15%" -> 15. Returns null when not numeric.
  function toNumber(value) {
    if (typeof value === 'number') return isFinite(value) ? value : null;
    if (value === null || value === undefined) return null;
    var s = String(value).trim();
    if (!s) return null;
    var negative = /^\(.*\)$/.test(s);
    s = s.replace(/^\(|\)$/g, '').replace(/[\s '’]/g, '');
    s = s.replace(/^[^\d+\-.,]+|[^\d.,]+$/g, '');
    if (!/^[+\-]?[\d.,]+$/.test(s)) return null;
    var lastComma = s.lastIndexOf(',');
    var lastDot = s.lastIndexOf('.');
    if (lastComma >= 0 && lastDot >= 0) {
      if (lastComma > lastDot) s = s.replace(/\./g, '').replace(',', '.');
      else s = s.replace(/,/g, '');
    } else if (lastComma >= 0) {
      var parts = s.split(',');
      var thousands = parts.length > 2 ||
        (parts.length === 2 && parts[1].length === 3 && parts[0].replace(/^[+\-]/, '').length <= 3);
      s = thousands ? s.replace(/,/g, '') : s.replace(',', '.');
    } else if ((s.match(/\./g) || []).length > 1) {
      s = s.replace(/\./g, '');
    }
    var n = Number(s);
    if (!isFinite(n)) return null;
    return negative ? -n : n;
  }

  var ISO_DATE = /^\d{4}-\d{2}-\d{2}([T ][\d:.]+(Z|[+\-]\d{2}:?\d{2})?)?$/;

  function isBlank(v) {
    return v === null || v === undefined || String(v).trim() === '' ||
      /^(na|n\/a|null|none|-|—)$/i.test(String(v).trim());
  }

  function quantile(sorted, q) {
    if (!sorted.length) return null;
    var pos = (sorted.length - 1) * q;
    var lo = Math.floor(pos);
    var hi = Math.ceil(pos);
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
  }

  function round(n) {
    return n === null ? null : Math.round(n * 1e6) / 1e6;
  }

  // Per-column profile: inferred type, blanks, distinct count, numeric stats
  // or top values. Use it before any analysis.
  function profile(rows) {
    var cols = rows.length ? Object.keys(rows[0]) : [];
    return cols.map(function (c) {
      var values = rows.map(function (r) {
        return r[c];
      });
      var present = values.filter(function (v) {
        return !isBlank(v);
      });
      var nums = present.map(toNumber).filter(function (n) {
        return n !== null;
      });
      var dates = present.filter(function (v) {
        return ISO_DATE.test(String(v).trim());
      });
      var type = 'text';
      if (present.length && nums.length === present.length) type = 'number';
      else if (present.length && dates.length === present.length) type = 'date';
      else if (present.length && nums.length >= present.length * 0.9) type = 'mostly-number';
      var counts = {};
      present.forEach(function (v) {
        var k = String(v).trim();
        counts[k] = (counts[k] || 0) + 1;
      });
      var out = {
        column: c,
        type: type,
        rows: values.length,
        blank: values.length - present.length,
        distinct: Object.keys(counts).length,
      };
      if (type === 'number' || type === 'mostly-number') {
        var sorted = nums.slice().sort(function (a, b) {
          return a - b;
        });
        var sum = nums.reduce(function (a, b) {
          return a + b;
        }, 0);
        out.min = sorted[0];
        out.max = sorted[sorted.length - 1];
        out.sum = round(sum);
        out.mean = round(sum / nums.length);
        out.median = round(quantile(sorted, 0.5));
        out.p25 = round(quantile(sorted, 0.25));
        out.p75 = round(quantile(sorted, 0.75));
        if (type === 'mostly-number') out.nonNumeric = present.length - nums.length;
      } else if (type === 'date') {
        var ds = dates.map(function (v) {
          return String(v).trim();
        }).sort();
        out.min = ds[0];
        out.max = ds[ds.length - 1];
      } else {
        out.top = Object.keys(counts)
          .sort(function (a, b) {
            return counts[b] - counts[a];
          })
          .slice(0, 5)
          .map(function (k) {
            return k + ' (' + counts[k] + ')';
          });
      }
      return out;
    });
  }

  var AGG = {
    count: function (vals) {
      return vals.length;
    },
    sum: function (vals) {
      return round(nums(vals).reduce(function (a, b) {
        return a + b;
      }, 0));
    },
    mean: function (vals) {
      var n = nums(vals);
      return n.length ? round(AGG.sum(n) / n.length) : null;
    },
    min: function (vals) {
      var n = nums(vals);
      return n.length ? Math.min.apply(null, n) : null;
    },
    max: function (vals) {
      var n = nums(vals);
      return n.length ? Math.max.apply(null, n) : null;
    },
    median: function (vals) {
      return round(quantile(nums(vals).sort(function (a, b) {
        return a - b;
      }), 0.5));
    },
    distinct: function (vals) {
      return new Set(vals.map(String)).size;
    },
  };

  function nums(vals) {
    return vals.map(toNumber).filter(function (n) {
      return n !== null;
    });
  }

  // groupBy(rows, ['region'], {revenue: 'sum', revenue_avg: ['revenue', 'mean'],
  //                             n: ['region', 'rows']})
  // Aggregates: rows (group size), count (non-blank values), sum, mean,
  // median, min, max, distinct. Blank cells are ignored except by rows.
  function groupBy(rows, keys, aggs) {
    keys = Array.isArray(keys) ? keys : [keys];
    var groups = {};
    var order = [];
    rows.forEach(function (r) {
      var k = JSON.stringify(keys.map(function (key) {
        return r[key];
      }));
      if (!groups[k]) {
        groups[k] = [];
        order.push(k);
      }
      groups[k].push(r);
    });
    return order.map(function (k) {
      var members = groups[k];
      var out = {};
      keys.forEach(function (key, i) {
        out[key] = JSON.parse(k)[i];
      });
      Object.keys(aggs || {}).forEach(function (name) {
        var spec = aggs[name];
        var col = Array.isArray(spec) ? spec[0] : name;
        var fn = Array.isArray(spec) ? spec[1] : spec;
        if (!AGG[fn] && fn !== 'rows') throw new Error('unknown aggregate ' + fn);
        if (fn === 'rows') {
          out[name] = members.length;
          return;
        }
        out[name] = AGG[fn](members.map(function (m) {
          return m[col];
        }).filter(function (v) {
          return !isBlank(v);
        }));
      });
      return out;
    });
  }

  function cell(v) {
    if (v === null || v === undefined) return '';
    if (Array.isArray(v)) return v.join(', ');
    return String(v).replace(/\|/g, '\\|').replace(/\n/g, ' ');
  }

  function markdown(rows, opts) {
    opts = opts || {};
    if (!rows.length) return '(no rows)';
    var cols = opts.columns || Object.keys(rows[0]);
    var shown = rows.slice(0, opts.limit || 50);
    var lines = ['| ' + cols.join(' | ') + ' |', '|' + cols.map(function () {
      return ' --- ';
    }).join('|') + '|'];
    shown.forEach(function (r) {
      lines.push('| ' + cols.map(function (c) {
        return cell(r[c]);
      }).join(' | ') + ' |');
    });
    if (rows.length > shown.length) lines.push('… ' + (rows.length - shown.length) + ' more rows');
    return lines.join('\n');
  }

  function csvField(v, d) {
    var s = v === null || v === undefined ? '' : String(v);
    return /[",\r\n]/.test(s) || s.indexOf(d) >= 0 ? '"' + s.replace(/"/g, '""') + '"' : s;
  }

  function toCsv(rows, opts) {
    opts = opts || {};
    var d = opts.delimiter || ',';
    if (!rows.length) return '';
    var cols = opts.columns || Object.keys(rows[0]);
    var out = [cols.map(function (c) {
      return csvField(c, d);
    }).join(d)];
    rows.forEach(function (r) {
      out.push(cols.map(function (c) {
        return csvField(r[c], d);
      }).join(d));
    });
    return out.join('\n') + '\n';
  }

  // Rows as an array of arrays of strings (for the Excel document tool).
  function toGrid(rows, opts) {
    opts = opts || {};
    if (!rows.length) return [];
    var cols = opts.columns || Object.keys(rows[0]);
    return [cols].concat(rows.map(function (r) {
      return cols.map(function (c) {
        return r[c] === null || r[c] === undefined ? '' : String(r[c]);
      });
    }));
  }

  return {
    fromText: fromText,
    detectDelimiter: detectDelimiter,
    parseRows: parseRows,
    parseCsv: parseCsv,
    toNumber: toNumber,
    isBlank: isBlank,
    profile: profile,
    groupBy: groupBy,
    markdown: markdown,
    toCsv: toCsv,
    toGrid: toGrid,
  };
})();
