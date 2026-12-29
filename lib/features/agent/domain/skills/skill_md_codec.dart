// SPDX-License-Identifier: MIT
import 'dart:convert';

/// The small YAML subset used by agentskills.io and the bundled Hermes skills.
/// Maps keep insertion order, including keys this runtime does not understand.
class SkillMdDocument {
  const SkillMdDocument(this.frontmatter, this.body);

  final Map<String, Object?> frontmatter;
  final String body;
}

class SkillMdException extends FormatException {
  const SkillMdException(super.message);
}

class SkillMdCodec {
  const SkillMdCodec();

  SkillMdDocument parse(String source) {
    final normalized = source
        .replaceFirst(RegExp(r'^\uFEFF'), '')
        .replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    if (lines.isEmpty || lines.first != '---') {
      throw const SkillMdException('SKILL.md needs YAML frontmatter.');
    }
    final end = lines.indexOf('---', 1);
    if (end < 0) {
      throw const SkillMdException('SKILL.md frontmatter is not closed.');
    }
    final yamlLines = <_YamlLine>[];
    for (final raw in lines.sublist(1, end)) {
      if (raw.trim().isEmpty) {
        yamlLines.add(const _YamlLine(-1, ''));
        continue;
      }
      final indent = raw.length - raw.trimLeft().length;
      if (raw.substring(0, indent).contains('\t')) {
        throw const SkillMdException(
          'Tabs are not allowed in YAML indentation.',
        );
      }
      yamlLines.add(_YamlLine(indent, raw.substring(indent)));
    }
    final cursor = _YamlCursor(yamlLines);
    final parsed = cursor.read(0);
    cursor.skipNonContentLines();
    if (parsed is! Map<String, Object?> || cursor.index != yamlLines.length) {
      throw const SkillMdException('SKILL.md frontmatter must be a map.');
    }
    final body = lines.sublist(end + 1).join('\n');
    return SkillMdDocument(parsed, body);
  }

  String serialize(SkillMdDocument document) {
    final out = <String>['---'];
    _emitMap(out, document.frontmatter, 0);
    out.add('---');
    return '${out.join('\n')}\n${document.body}';
  }

  void _emitMap(List<String> out, Map<String, Object?> map, int indent) {
    for (final entry in map.entries) {
      final key = '${' ' * indent}${entry.key}:';
      final value = entry.value;
      if (value is Map<String, Object?>) {
        out.add(key);
        _emitMap(out, value, indent + 2);
      } else if (value is List) {
        if (value.every((item) => item is! Map && item is! List)) {
          out.add('$key [${value.map(_scalar).join(', ')}]');
        } else {
          out.add(key);
          for (final item in value) {
            if (item is Map<String, Object?>) {
              out.add('${' ' * (indent + 2)}- ');
              _emitMap(out, item, indent + 4);
            } else {
              out.add('${' ' * (indent + 2)}- ${_scalar(item)}');
            }
          }
        }
      } else if (value is String && value.contains('\n')) {
        out.add('$key |${value.endsWith('\n') ? '' : '-'}');
        final lines = value.endsWith('\n')
            ? value.substring(0, value.length - 1).split('\n')
            : value.split('\n');
        for (final line in lines) {
          out.add('${' ' * (indent + 2)}$line');
        }
      } else {
        out.add('$key ${_scalar(value)}');
      }
    }
  }

  String _scalar(Object? value) {
    if (value == null) return 'null';
    if (value is bool || value is num) return '$value';
    return jsonEncode(value.toString());
  }
}

class _YamlLine {
  const _YamlLine(this.indent, this.text);
  final int indent;
  final String text;
}

class _YamlCursor {
  _YamlCursor(this.lines);
  final List<_YamlLine> lines;
  int index = 0;

  // Comments are trivia only outside scalar blocks. Keep them in the token
  // stream so _readBlock can preserve hash-prefixed content verbatim.
  void skipNonContentLines() {
    while (index < lines.length &&
        (lines[index].indent == -1 || lines[index].text.startsWith('#'))) {
      index++;
    }
  }

  Object? read(int indent) {
    skipNonContentLines();
    if (index >= lines.length) return <String, Object?>{};
    if (lines[index].indent != indent) {
      throw const SkillMdException('Invalid YAML indentation.');
    }
    if (lines[index].text.startsWith('- ')) return _readList(indent);
    return _readMap(indent);
  }

  Map<String, Object?> _readMap(int indent) {
    final result = <String, Object?>{};
    while (index < lines.length) {
      skipNonContentLines();
      if (index >= lines.length || lines[index].indent != indent) break;
      final text = lines[index].text;
      final colon = text.indexOf(':');
      if (colon < 1 || text.startsWith('- ')) {
        throw const SkillMdException('Invalid YAML map entry.');
      }
      final key = text.substring(0, colon).trim();
      if (result.containsKey(key)) {
        throw SkillMdException('Duplicate YAML key: $key');
      }
      final raw = text.substring(colon + 1).trim();
      index++;
      if (raw == '|' || raw == '|-' || raw == '>' || raw == '>-') {
        result[key] = _readBlock(
          indent,
          folded: raw.startsWith('>'),
          keepFinalNewline: !raw.endsWith('-'),
        );
      } else if (raw.isEmpty) {
        skipNonContentLines();
        result[key] = index < lines.length && lines[index].indent > indent
            ? read(lines[index].indent)
            : null;
      } else {
        result[key] = _value(raw);
      }
    }
    return result;
  }

  List<Object?> _readList(int indent) {
    final result = <Object?>[];
    while (index < lines.length) {
      skipNonContentLines();
      if (index >= lines.length ||
          lines[index].indent != indent ||
          !lines[index].text.startsWith('- ')) {
        break;
      }
      final raw = lines[index].text.substring(2).trim();
      index++;
      skipNonContentLines();
      if (raw.contains(': ') && !raw.startsWith('"') && !raw.startsWith("'")) {
        final colon = raw.indexOf(':');
        final first = <String, Object?>{
          raw.substring(0, colon).trim(): _value(
            raw.substring(colon + 1).trim(),
          ),
        };
        if (index < lines.length && lines[index].indent > indent) {
          final rest = read(lines[index].indent);
          if (rest is! Map<String, Object?>) {
            throw const SkillMdException('Invalid YAML list map.');
          }
          first.addAll(rest);
        }
        result.add(first);
      } else if (raw.isEmpty &&
          index < lines.length &&
          lines[index].indent > indent) {
        result.add(read(lines[index].indent));
      } else {
        result.add(_value(raw));
      }
    }
    return result;
  }

  String _readBlock(
    int indent, {
    required bool folded,
    required bool keepFinalNewline,
  }) {
    final block = <String>[];
    int? blockIndent;
    while (index < lines.length &&
        (lines[index].indent > indent || lines[index].indent == -1)) {
      if (lines[index].indent == -1) {
        block.add('');
        index++;
        continue;
      }
      blockIndent ??= lines[index].indent;
      final line = lines[index];
      if (line.indent < blockIndent) {
        if (line.text.startsWith('#')) break;
        throw const SkillMdException('Invalid YAML block indentation.');
      }
      block.add('${' ' * (line.indent - blockIndent)}${line.text}');
      index++;
    }
    final value = block.join(folded ? ' ' : '\n');
    return keepFinalNewline ? '$value\n' : value;
  }

  Object? _value(String raw) {
    if (raw.startsWith('[') && raw.endsWith(']')) {
      final inside = raw.substring(1, raw.length - 1).trim();
      if (inside.isEmpty) return <Object?>[];
      return _splitFlow(inside).map(_value).toList();
    }
    if (raw.startsWith('{') && raw.endsWith('}')) {
      final result = <String, Object?>{};
      for (final item in _splitFlow(raw.substring(1, raw.length - 1))) {
        final colon = item.indexOf(':');
        if (colon < 1) throw const SkillMdException('Invalid inline YAML map.');
        result[item.substring(0, colon).trim()] = _value(
          item.substring(colon + 1).trim(),
        );
      }
      return result;
    }
    if (raw.startsWith('"')) {
      try {
        return jsonDecode(raw);
      } on FormatException {
        throw const SkillMdException('Invalid quoted YAML string.');
      }
    }
    if (raw.startsWith("'")) {
      if (!raw.endsWith("'")) {
        throw const SkillMdException('Invalid quoted YAML string.');
      }
      return raw.substring(1, raw.length - 1).replaceAll("''", "'");
    }
    if (raw == 'null' || raw == '~') return null;
    if (raw == 'true') return true;
    if (raw == 'false') return false;
    final number = num.tryParse(raw);
    if (number != null) return number;
    return raw;
  }

  List<String> _splitFlow(String source) {
    final parts = <String>[];
    var quote = '';
    var start = 0;
    for (var i = 0; i < source.length; i++) {
      final c = source[i];
      if (c == quote) {
        quote = '';
      } else if (quote.isEmpty && (c == '"' || c == "'")) {
        quote = c;
      } else if (quote.isEmpty && c == ',') {
        parts.add(source.substring(start, i).trim());
        start = i + 1;
      }
    }
    parts.add(source.substring(start).trim());
    return parts;
  }
}
