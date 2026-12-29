// Small, network-free helpers for execute_code cells.
// The runtime loads this asset into the isolated JavaScript world.
var UnboundCode = Object.freeze((function () {
  'use strict';

  function parseCsv(text, delimiter) {
    delimiter = delimiter || ',';
    if (delimiter.length !== 1) throw new TypeError('delimiter must be one character');
    var rows = [], row = [], field = '', quoted = false;
    text = String(text);
    for (var i = 0; i < text.length; i++) {
      var c = text[i];
      if (quoted) {
        if (c === '"' && text[i + 1] === '"') { field += '"'; i++; }
        else if (c === '"') quoted = false;
        else field += c;
      } else if (c === '"') quoted = true;
      else if (c === delimiter) { row.push(field); field = ''; }
      else if (c === '\r' || c === '\n') {
        if (c === '\r' && text[i + 1] === '\n') i++;
        row.push(field); rows.push(row); row = []; field = '';
      } else field += c;
    }
    if (quoted) throw new SyntaxError('unclosed CSV quote');
    if (field || row.length) { row.push(field); rows.push(row); }
    return rows;
  }

  function writeCsv(rows, delimiter) {
    delimiter = delimiter || ',';
    if (delimiter.length !== 1) throw new TypeError('delimiter must be one character');
    return rows.map(function (row) {
      return row.map(function (value) {
        var text = value == null ? '' : String(value);
        return text.includes(delimiter) || /["\r\n]/.test(text)
          ? '"' + text.replace(/"/g, '""') + '"' : text;
      }).join(delimiter);
    }).join('\n') + (rows.length ? '\n' : '');
  }

  function excelDate(serial) {
    var value = Number(serial);
    if (!Number.isFinite(value)) throw new TypeError('invalid Excel date');
    return new Date(Date.UTC(1899, 11, 30) + value * 86400000);
  }

  function sum(values) {
    return values.reduce(function (total, value) {
      var number = Number(value);
      if (!Number.isFinite(number)) throw new TypeError('invalid number');
      return total + number;
    }, 0);
  }

  function mean(values) {
    return values.length ? sum(values) / values.length : null;
  }

  return { parseCsv: parseCsv, writeCsv: writeCsv, excelDate: excelDate,
    sum: sum, mean: mean };
})());
