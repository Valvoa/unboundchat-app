// SPDX-License-Identifier: MIT
/// Strict location-only companion to the review-oriented inventory updater.
library;

import 'dart:convert';
import 'dart:io';

import '../test/support/private_file_io_scan.dart';

void main(List<String> arguments) {
  try {
    var root = Directory.current;
    String? inventoryPath;
    var write = false;
    for (var i = 0; i < arguments.length; i++) {
      switch (arguments[i]) {
        case '--write':
          write = true;
        case '--root' when i + 1 < arguments.length:
          root = Directory(arguments[++i]);
        case '--inventory' when i + 1 < arguments.length:
          inventoryPath = arguments[++i];
        default:
          throw const FormatException(
            'Usage: dart run tool/private_file_inventory_rekey.dart '
            '[--root DIRECTORY] [--inventory FILE] [--write]',
          );
      }
    }
    final file = File(
      inventoryPath ?? '${root.path}/$privateFileInventoryPath',
    );
    final original = file.readAsStringSync();
    final inventory = (jsonDecode(original) as Map).cast<String, dynamic>();
    final invalid = validatePrivateFileInventory(inventory);
    if (invalid.isNotEmpty) throw FormatException(invalid.join('\n'));
    final rows = (inventory['entries'] as List)
        .map((row) => (row as Map).cast<String, dynamic>())
        .toList();
    final sites = scanPrivateFileIo(sourceRoot: root).toList();
    final matches = <int, PrivateIoSite>{};
    final remaining = rows.asMap().keys.toSet();

    bool sameCall(Map<String, dynamic> row, PrivateIoSite site) =>
        site
            .toJson()
            .entries
            .where((e) => !_locationKeys.contains(e.key))
            .every((e) => row[e.key] == e.value) &&
        row['keyExpression'] == site.keyExpression;

    // Reserve unchanged sites before considering moves of identical calls.
    for (final site in sites.toList()) {
      final exact = remaining
          .where(
            (i) =>
                rows[i]['file'] == site.file &&
                rows[i]['declaration'] == site.declaration &&
                sameCall(rows[i], site),
          )
          .toList();
      if (exact.length == 1) {
        final index = exact.single;
        matches[index] = site;
        remaining.remove(index);
        sites.remove(site);
      }
    }
    final errors = <String>[];
    for (final site in sites) {
      final candidates = remaining
          .where((i) => sameCall(rows[i], site))
          .toList();
      if (candidates.length != 1) {
        errors.add(
          '${site.diagnostic}: ${candidates.isEmpty ? 'NEW or CHANGED' : 'AMBIGUOUS move'}; ${site.anchor}',
        );
        continue;
      }
      final index = candidates.single;
      matches[index] = site;
      remaining.remove(index);
    }
    for (final index in remaining) {
      final row = rows[index];
      errors.add(
        '${row['file']} ${row['declaration']} ${row['operation']} '
        '#${row['ordinal']}: REMOVED, CHANGED or AMBIGUOUS; ${row['anchor']}',
      );
    }
    if (errors.isNotEmpty) throw FormatException(errors.join('\n'));

    final updated = {
      ...inventory,
      'entries': [
        for (var i = 0; i < rows.length; i++)
          {
            ...rows[i],
            'file': matches[i]!.file,
            'declaration': matches[i]!.declaration,
          },
      ],
    };
    // Includes reviewed evidence and schema checks; no partial plan is written.
    final problems = checkPrivateFileIo(sourceRoot: root, inventory: updated);
    if (problems.isNotEmpty) throw FormatException(problems.join('\n'));
    final replacements = <(int, int, String)>[];
    final spans = _locationSpans(original);
    for (var i = 0; i < rows.length; i++) {
      for (final key in _locationKeys) {
        final value = (updated['entries'] as List)[i][key];
        if (rows[i][key] == value) continue;
        final span = spans[(i, key)];
        if (span == null) throw FormatException('Missing entry $i $key span');
        replacements.add((span.$1, span.$2, jsonEncode(value)));
        stdout.writeln(
          '${rows[i]['file']} ${rows[i]['declaration']}: '
          '$key ${jsonEncode(rows[i][key])} -> ${jsonEncode(value)}',
        );
      }
    }
    var output = original;
    replacements.sort((a, b) => b.$1.compareTo(a.$1));
    for (final (start, end, value) in replacements) {
      output = output.replaceRange(start, end, value);
    }
    // Never serialize the whole document: retain order, whitespace and escapes.
    if (write && replacements.isNotEmpty) file.writeAsStringSync(output);
    stdout.writeln(
      replacements.isEmpty
          ? 'No planned changes.'
          : '${write ? 'Applied' : 'Planned'} ${replacements.length} location key changes.',
    );
  } on Object catch (error) {
    stderr.writeln('Inventory re-key refused: $error');
    exitCode = 1;
  }
}

const _locationKeys = {'file', 'declaration'};

/// Walk already validated JSON tokens to locate only direct entry properties.
/// A textual search could accidentally change evidence or strings in reasons.
Map<(int, String), (int, int)> _locationSpans(String source) {
  final tokens = RegExp(
    r'"(?:[^"\\]|\\.)*"|[{}\[\]:,]|[^\s{}\[\]:,]+',
  ).allMatches(source).toList();
  var position = 0;
  final spans = <(int, String), (int, int)>{};
  void value(List<Object> path) {
    final token = tokens[position++];
    final text = token.group(0)!;
    if (text == '{') {
      final keys = <String>{};
      while (tokens[position].group(0) != '}') {
        final key = jsonDecode(tokens[position++].group(0)!) as String;
        if (!keys.add(key)) throw FormatException('Duplicate JSON key: $key');
        position++; // colon
        value([...path, key]);
        if (tokens[position].group(0) == ',') position++;
      }
      position++;
    } else if (text == '[') {
      var index = 0;
      while (tokens[position].group(0) != ']') {
        value([...path, index++]);
        if (tokens[position].group(0) == ',') position++;
      }
      position++;
    } else if (path.length == 3 &&
        path[0] == 'entries' &&
        path[1] is int &&
        _locationKeys.contains(path[2])) {
      spans[(path[1] as int, path[2] as String)] = (token.start, token.end);
    }
  }

  value([]);
  return spans;
}
