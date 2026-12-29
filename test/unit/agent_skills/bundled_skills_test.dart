// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Contract tests for the bundled agent skills under `assets/agent_skills/`.
///
/// They read the files straight from disk so the package format is checked
/// without an asset bundle: the manifest and the tree agree, every SKILL.md
/// has valid Hermes-style frontmatter, skills only name tools the on-device
/// runtime provides (terminal tools only in skills gated on a connected PC),
/// and the JavaScript helpers stay import-free.
void main() {
  final root = Directory('assets/agent_skills');

  // Flutter asset folders are not recursive: a directory missing from
  // pubspec.yaml silently drops its files from the app bundle.
  test('every skill directory with files is listed in pubspec assets', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final dirs = <String>{
      for (final entity in root.listSync(recursive: true))
        if (entity is File)
          '${entity.parent.path.replaceAll(Platform.pathSeparator, '/')}/',
    };
    final missing =
        dirs.where((dir) => !pubspec.contains('    - $dir\n')).toList()..sort();
    expect(missing, isEmpty, reason: 'Add these to pubspec.yaml assets');
  });
  final manifest =
      jsonDecode(File('${root.path}/manifest.json').readAsStringSync())
          as Map<String, dynamic>;
  final skills = (manifest['skills'] as List<dynamic>)
      .cast<Map<String, dynamic>>();

  List<String> filesOf(Map<String, dynamic> skill) =>
      (skill['files'] as List<dynamic>).cast<String>();

  String read(String relative) =>
      File('${root.path}/$relative').readAsStringSync();

  bool isPcSkill(Map<String, dynamic> skill) =>
      (skill['requires_tools'] as List<dynamic>).contains('terminal');

  test('manifest lists exactly the files on disk', () {
    final onDisk = root
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.substring(root.path.length + 1))
        .map((p) => p.replaceAll(r'\', '/'))
        .toSet();
    final listed = <String>{
      'manifest.json',
      manifest['notice'] as String,
      ...(manifest['categories'] as List<dynamic>).cast<String>(),
      for (final skill in skills)
        for (final file in filesOf(skill)) '${skill['path']}/$file',
    };
    expect(listed.difference(onDisk), isEmpty, reason: 'listed, not on disk');
    expect(onDisk.difference(listed), isEmpty, reason: 'on disk, not listed');
    final names = skills.map((s) => s['name']).toList();
    expect(names.toSet().length, names.length, reason: 'duplicate names');
  });

  test('every category has a DESCRIPTION.md', () {
    final categories = skills.map((s) => s['category'] as String).toSet();
    for (final category in categories) {
      expect(
        (manifest['categories'] as List<dynamic>),
        contains('$category/DESCRIPTION.md'),
      );
      final text = read('$category/DESCRIPTION.md');
      expect(text, startsWith('---\ndescription: '), reason: category);
    }
  });

  test('NOTICE carries the Hermes Agent MIT notice', () {
    final notice = read(manifest['notice'] as String);
    expect(notice, contains('MIT License'));
    expect(notice, contains('Copyright (c) 2025 Nous Research'));
    expect(notice, contains('THE SOFTWARE IS PROVIDED "AS IS"'));
  });

  // The owner licensed the skills written for UnboundChat under MIT (#3229).
  // `web` is a further first-party skill that was MIT already.
  test('skills written for UnboundChat declare MIT in all three places', () {
    final inventory = File('docs/oss/asset-licenses.md').readAsStringSync();
    for (final path in const [
      'autonomous-ai-agents/unboundchat-agent',
      'creative/writing',
      'data-science/data-analysis',
      'productivity/summarize',
      'productivity/tracker',
      'research/deep-research',
      'research/weather',
      'research/web-research',
    ]) {
      final entry = skills.where((s) => s['path'] == path).toList();
      expect(entry, hasLength(1), reason: path);
      expect(entry.single['source'], 'unboundchat', reason: path);
      expect(entry.single['license'], 'MIT', reason: path);
      final fm = _Frontmatter.parse(read('$path/SKILL.md'));
      expect(fm.value('license'), 'MIT', reason: path);
      expect(
        inventory,
        contains('| `$path` | `unboundchat` | MIT |\n'),
        reason: path,
      );
    }
  });

  group('SKILL.md frontmatter', () {
    for (final skill in skills) {
      final path = skill['path'] as String;
      test(path, () {
        final text = read('$path/SKILL.md');
        final fm = _Frontmatter.parse(text);
        final dirName = path.split('/').last;

        expect(fm.value('name'), dirName);
        expect(fm.value('name'), matches(RegExp(r'^[a-z0-9_-]{1,64}$')));
        expect(skill['name'], dirName);
        expect(skill['category'], path.split('/').first);

        final description = fm.value('description');
        expect(description, isNotNull);
        expect(description, startsWith('Use when '));
        expect(description!.length, lessThanOrEqualTo(60));
        expect(description, endsWith('.'));

        expect(fm.value('license'), isNotNull);
        expect(fm.value('license'), skill['license']);
        expect(fm.value('version'), isNotNull);
        expect(fm.value('author'), isNotNull);
        // `platforms` gates on the HOST OS; Android/iOS hosts would hide it.
        expect(fm.value('platforms'), isNull);

        expect(fm.nested('source'), skill['source']);
        expect(skill['provenance'], 'bundled');
        final source = skill['source'] as String;
        expect(
          source == 'unboundchat' ||
              RegExp(
                r'^hermes-agent@6f7a7991 skills/[a-z0-9/_-]+$',
              ).hasMatch(source),
          isTrue,
          reason: source,
        );
        if (source.startsWith('hermes-agent')) {
          expect(skill['license'], 'MIT');
        }

        expect(fm.list('requires_tools'), skill['requires_tools']);
        expect(fm.body.trim(), isNotEmpty);
        expect(text.length, lessThanOrEqualTo(100000));
      });
    }
  });

  // p30 report #2: a bura question burned five page reads on DHMZ and map
  // sites and answered from stale search snippets, while the keyless
  // Open-Meteo JSON APIs had the answer. The weather skill routes there.
  test('weather skill is bundled for phones and uses keyless JSON APIs', () {
    final weather = skills.where((s) => s['name'] == 'weather').toList();
    expect(weather, hasLength(1), reason: 'weather skill missing');
    expect(weather.single['requires_tools'], isEmpty);
    final text = read('${weather.single['path']}/SKILL.md');
    final fm = _Frontmatter.parse(text);
    // The prompt index cuts descriptions after 57 characters.
    expect(fm.value('description')!.length, lessThanOrEqualTo(57));
    expect(fm.value('description'), contains('weather'));
    expect(fm.value('description'), contains('wind'));
    for (final endpoint in const [
      'https://geocoding-api.open-meteo.com/v1/search?',
      'https://api.open-meteo.com/v1/forecast?',
      'https://marine-api.open-meteo.com/v1/marine?',
    ]) {
      expect(text, contains(endpoint));
    }
    expect(text, contains('wind_gusts_10m'));
    expect(text, contains('timezone=auto'));
    expect(text, contains('`web_extract`'));
    expect(text, contains('status: empty'));
    // A keyless source only: no account, key or paid plan is ever needed.
    expect(text.toLowerCase(), isNot(contains('apikey')));
    expect(text.toLowerCase(), isNot(contains('api_key')));
  });

  test('related_skills resolve inside the bundle', () {
    final names = skills.map((s) => s['name'] as String).toSet();
    for (final skill in skills) {
      final fm = _Frontmatter.parse(read('${skill['path']}/SKILL.md'));
      for (final related in fm.list('related_skills')) {
        expect(names, contains(related), reason: '${skill['name']}');
      }
    }
  });

  group('tool references', () {
    for (final skill in skills) {
      final path = skill['path'] as String;
      final pc = isPcSkill(skill);
      test(path, () {
        for (final file in filesOf(skill)) {
          if (!file.endsWith('.md') && !file.endsWith('.js')) continue;
          final text = read('$path/$file');
          final where = '$path/$file';

          for (final m in _foreignTool.allMatches(text)) {
            fail('$where names a tool the app does not have: ${m[0]}');
          }
          for (final m in _bridgeCall.allMatches(text)) {
            expect(_platformTools, contains(m[1]), reason: where);
          }
          if (!pc) {
            if (!file.endsWith('.md')) continue;
            for (final m in _snakeCall.allMatches(text)) {
              expect(_platformTools, contains(m[1]), reason: where);
            }
            if (skill['name'] != 'unboundchat-agent') {
              expect(
                _terminalMention.hasMatch(text),
                isFalse,
                reason:
                    '$where uses terminal/process without '
                    'requires_tools: [terminal]',
              );
            }
          }
        }
      });
    }
  });

  group('no Hermes-host leftovers', () {
    for (final skill in skills) {
      final path = skill['path'] as String;
      test(path, () {
        for (final file in filesOf(skill)) {
          final text = read('$path/$file');
          final where = '$path/$file';
          for (final pattern in _hermesHost) {
            expect(pattern.hasMatch(text), isFalse, reason: '$where: $pattern');
          }
          // Script headers may name the Python file they port.
          if (isPcSkill(skill) || !file.endsWith('.md')) continue;
          for (final pattern in _terminalOnly) {
            expect(pattern.hasMatch(text), isFalse, reason: '$where: $pattern');
          }
        }
      });
    }
  });

  group('JavaScript helpers', () {
    final scripts = <String>[
      for (final skill in skills)
        for (final file in filesOf(skill))
          if (file.endsWith('.js')) '${skill['path']}/$file',
    ];

    test('only JavaScript lives in scripts/', () {
      for (final skill in skills) {
        for (final file in filesOf(skill)) {
          if (file.startsWith('scripts/')) {
            expect(file, endsWith('.js'), reason: '${skill['path']}/$file');
          }
        }
      }
      expect(scripts, isNotEmpty);
    });

    for (final script in scripts) {
      test(script, () {
        final text = read(script);
        expect(_unbalanced(text), isNull, reason: script);
        expect(text, isNot(contains('require(')));
        expect(
          RegExp(r'^\s*(import|export)\s', multiLine: true).hasMatch(text),
          isFalse,
        );
        expect(text, isNot(contains('module.exports')));
        expect(text, isNot(contains('fetch(')));
        expect(text, isNot(contains('XMLHttpRequest')));
        expect(text, isNot(contains('WebSocket')));
        expect(
          RegExp(
            r'^var [A-Z][A-Za-z]* = \(function \(\) \{$',
            multiLine: true,
          ).allMatches(text).length,
          1,
          reason: 'one global helper object per script',
        );
      });
    }
  });

  final node = _which('node');
  test(
    'grounded-citations ledger smoke test (node)',
    () {
      final script = File(
        '${root.path}/research/grounded-citations/scripts/sources.js',
      ).absolute.path;
      final result = Process.runSync(node!, ['-e', _ledgerSmoke(script)]);
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      expect(result.stdout, contains('SMOKE OK'));
    },
    skip: node == null ? 'node is not installed' : false,
  );
}

/// Tools the on-device runtime provides (Hermes names), per the runtime v2
/// plan. Connector and MCP tools are referred to generically in skills.
const _platformTools = <String>{
  'todo_list',
  'clarify',
  'memory',
  'session_search',
  'skills_list',
  'skill_view',
  'skill_manage',
  'delegate_task',
  'execute_code',
  'cronjob',
  'web_search',
  'web_extract',
  'browser_navigate',
  'browser_snapshot',
  'browser_click',
  'browser_type',
  'browser_press',
  'browser_scroll',
  'browser_back',
  'browser_vision',
  'browser_console',
  'browser_dialog',
  'browser_get_images',
  'browser_tabs',
  'browser_upload',
  'browser_wait',
  'browser_check',
  'browser_select',
  'browser_dropdown_options',
  'browser_forward',
  'browser_reload',
  'browser_close',
  'browser_search',
  'browser_find',
  'browser_extract',
  'browser_checkpoint',
  'read_file',
  'write_file',
  'patch',
  'search_files',
  'vision_analyze',
  'image_generate',
  'text_to_speech',
  'send_notification',
  'reminder',
  'tasks',
  'terminal',
  'process',
};

/// Hermes (and legacy app) tool names that do not exist in the app.
final _foreignTool = RegExp(
  r'\b(browser_cdp|browser_exec|browser_vault_\w+|cronjob_manage|'
  r'process_manage|send_message|video_analyze|video_generate|x_search|'
  r'ha_(call_service|get_state|list_entities|list_services)|feishu_\w+|'
  r'yb_\w+|kanban_\w+|computer_use|read_terminal|close_terminal|'
  r'(open|close|read|annotate|desktop|drive)_preview|desktop_project|'
  r'apply_layout|focus_pane|gui_tour|show_tip|react_to_message|'
  r'read_window_below|mixture_of_agents|'
  r'agent_(web|fetch|workspace|project|connector|browser|ssh|skill|memory|'
  r'run_javascript|ask_user|update_plan|generate_image|text_to_speech)\w*)\b',
);

/// `tools.<name>(` calls through the execute_code bridge.
final _bridgeCall = RegExp(r'\btools\.([a-z_]+)\(');

/// snake_case identifiers used as calls, e.g. `web_extract(urls=[...])`.
final _snakeCall = RegExp(r'(?<![.\w$])([a-z][a-z0-9]*(?:_[a-z0-9]+)+)\(');

final _terminalMention = RegExp(r'`(terminal|process)`|\b(terminal|process)\(');

/// Hermes host paths and CLI, banned everywhere.
final _hermesHost = <RegExp>[
  RegExp(r'~/\.hermes'),
  RegExp(r'HERMES_HOME'),
  RegExp(
    r'\bhermes\s+(skills|config|model|cron|curator|setup|gateway|chat|auth|'
    r'tools|update|doctor)\b',
  ),
];

/// Shell and Python usage that only makes sense on a connected PC.
final _terminalOnly = <RegExp>[
  RegExp(r'\bpip3? install\b'),
  RegExp(r'\bpython3?\s+(-[cm]\b|\S+\.py\b)'),
  RegExp(r'\bcurl\s'),
  RegExp(r'\bnpx\s'),
  RegExp(r'\bscripts/\S+\.(py|sh)\b'),
];

String? _which(String command) {
  if (!Platform.isLinux && !Platform.isMacOS) return null;
  final result = Process.runSync('sh', ['-c', 'command -v $command']);
  if (result.exitCode != 0) return null;
  final path = (result.stdout as String).trim();
  return path.isEmpty ? null : path;
}

/// Returns a description of the first bracket imbalance, or null. Skips
/// strings, template literals, comments and (heuristically) regex literals.
String? _unbalanced(String source) {
  const pairs = {')': '(', ']': '[', '}': '{'};
  final stack = <String>[];
  var i = 0;
  var lastSignificant = '';
  while (i < source.length) {
    final c = source[i];
    final next = i + 1 < source.length ? source[i + 1] : '';
    if (c == '/' && next == '/') {
      i = source.indexOf('\n', i);
      if (i < 0) break;
      continue;
    }
    if (c == '/' && next == '*') {
      final end = source.indexOf('*/', i + 2);
      if (end < 0) return 'unterminated block comment';
      i = end + 2;
      continue;
    }
    if (c == '"' || c == "'" || c == '`') {
      i++;
      while (i < source.length && source[i] != c) {
        if (source[i] == r'\') i++;
        if (c != '`' && i < source.length && source[i] == '\n') {
          return 'unterminated string at offset $i';
        }
        i++;
      }
      if (i >= source.length) return 'unterminated string';
      i++;
      lastSignificant = 'a';
      continue;
    }
    if (c == '/' && _startsRegex(source, i, lastSignificant)) {
      i++;
      var inClass = false;
      while (i < source.length) {
        final r = source[i];
        if (r == r'\') {
          i += 2;
          continue;
        }
        if (r == '\n') return 'unterminated regex at offset $i';
        if (r == '[') inClass = true;
        if (r == ']') inClass = false;
        if (r == '/' && !inClass) break;
        i++;
      }
      i++;
      lastSignificant = 'a';
      continue;
    }
    if ('([{'.contains(c)) stack.add(c);
    if (pairs.containsKey(c)) {
      if (stack.isEmpty || stack.removeLast() != pairs[c]) {
        return 'unbalanced "$c" at offset $i';
      }
    }
    if (c.trim().isNotEmpty) lastSignificant = c;
    i++;
  }
  return stack.isEmpty ? null : 'unclosed "${stack.last}"';
}

/// Whether a `/` at [index] opens a regex literal rather than dividing.
bool _startsRegex(String source, int index, String lastSignificant) {
  if (lastSignificant.isEmpty || '(,=:[!&|?{};+'.contains(lastSignificant)) {
    return true;
  }
  final before = source.substring(0, index).trimRight();
  return RegExp(
    r'(^|[^\w$])(return|typeof|case|in|of|yield|await|void|delete|else|do)$',
  ).hasMatch(before);
}

String _ledgerSmoke(String scriptPath) =>
    '''
const fs = require('fs');
eval(fs.readFileSync(${jsonEncode(scriptPath)}, 'utf8') + ';globalThis.S = Sources;');
const mem = {};
const io = {read: async (p) => (p in mem ? mem[p] : null), write: async (p, t) => { mem[p] = t; }};
(async () => {
  const log = console.log; console.log = () => {};
  await S.reset({io});
  const a = await S.add(['https://a.example/x/', 'https://b.example/y#frag'], {io});
  const again = await S.add('https://a.example/x', {io, title: 'A'});
  if (a[0].id !== 1 || a[1].id !== 2 || again[0].id !== 1) throw new Error('ids');
  await S.quote(1, 'less dense than water', {io, evidence: 'Ice is _less_ dense than [water](https://w).'});
  let rejected = false;
  try { await S.quote(1, 'denser than water here', {io, evidence: 'nope'}); } catch (e) { rejected = true; }
  if (!rejected) throw new Error('paraphrase accepted');
  mem['/d.md'] = 'Ice floats on liquid water today.[1][2]\\n';
  await S.render({io, replaceIn: '/d.md'});
  const ok = await S.verify('/d.md', {io, minCoverage: 1});
  const bad = await S.verify(null, {io, text: 'This cites a missing source.[9]'});
  console.log = log;
  if (ok.code !== 0 || bad.code !== 1) throw new Error('verify ' + ok.code + bad.code);
  console.log('SMOKE OK');
})().catch((e) => { console.error(e); process.exit(1); });
''';

class _Frontmatter {
  _Frontmatter(this.lines, this.body);

  final List<String> lines;
  final String body;

  static _Frontmatter parse(String text) {
    expect(text, startsWith('---\n'), reason: 'frontmatter must start at 0');
    final end = text.indexOf('\n---\n', 3);
    expect(end, greaterThan(0), reason: 'frontmatter must close');
    return _Frontmatter(
      text.substring(4, end).split('\n'),
      text.substring(end + 5),
    );
  }

  /// Top-level `key: value`, unquoted.
  String? value(String key) {
    for (final line in lines) {
      if (line.startsWith('$key:')) {
        return _unquote(line.substring(key.length + 1).trim());
      }
    }
    return null;
  }

  /// First indented `key: value` (metadata.hermes.* / metadata.unboundchat.*).
  String? nested(String key) {
    final pattern = RegExp('^\\s+$key:\\s*(.*)\$');
    for (final line in lines) {
      final m = pattern.firstMatch(line);
      if (m != null) return _unquote(m[1]!.trim());
    }
    return null;
  }

  List<String> list(String key) {
    final raw = nested(key);
    if (raw == null || raw.isEmpty) return const [];
    expect(raw, matches(RegExp(r'^\[.*\]$')), reason: '$key must be a list');
    return raw
        .substring(1, raw.length - 1)
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  static String _unquote(String v) {
    if (v.length >= 2 &&
        ((v.startsWith('"') && v.endsWith('"')) ||
            (v.startsWith("'") && v.endsWith("'")))) {
      return v.substring(1, v.length - 1);
    }
    return v;
  }
}
