// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:re_highlight/re_highlight.dart';
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';

/// Raw text and syntax scope; colours are resolved at paint time per theme.
typedef CodeToken = ({String text, String? scope});

/// A structural key avoids hash collisions and includes the fence language.
typedef CodeHighlightKey = ({String code, String language});

const _aliases = {
  'py': 'python',
  'js': 'javascript',
  'jsx': 'javascript',
  'ts': 'typescript',
  'tsx': 'typescript',
  'sh': 'bash',
  'shell': 'bash',
  'zsh': 'bash',
  'yml': 'yaml',
  'html': 'xml',
  'htm': 'xml',
  'md': 'markdown',
  'c++': 'cpp',
  'rs': 'rust',
  'kt': 'kotlin',
};

String codeLanguage(String language) {
  final name = language.trim().split(RegExp(r'\s+')).first.toLowerCase();
  return _aliases[name] ?? name;
}

const _supported = {
  'python',
  'javascript',
  'typescript',
  'dart',
  'kotlin',
  'swift',
  'java',
  'c',
  'cpp',
  'go',
  'rust',
  'sql',
  'json',
  'yaml',
  'bash',
  'xml',
  'css',
  'markdown',
};

Mode? _grammar(String language) => switch (language) {
  'python' => langPython,
  'javascript' => langJavascript,
  'typescript' => langTypescript,
  'dart' => langDart,
  'kotlin' => langKotlin,
  'swift' => langSwift,
  'java' => langJava,
  'c' => langC,
  'cpp' => langCpp,
  'go' => langGo,
  'rust' => langRust,
  'sql' => langSql,
  'json' => langJson,
  'yaml' => langYaml,
  'bash' => langBash,
  'xml' => langXml,
  'css' => langCss,
  'markdown' => langMarkdown,
  _ => null,
};

/// Bounded LRU of in-flight and finished parses. Streaming fences never enter it.
class CodeHighlightCache {
  CodeHighlightCache({this.capacity = 48});
  static final shared = CodeHighlightCache();
  final int capacity;
  final _entries = <CodeHighlightKey, _HighlightEntry>{};

  CodeHighlightKey keyFor(String code, String language) =>
      (code: code, language: codeLanguage(language));

  Future<List<CodeToken>> highlight(String code, String language) {
    final key = keyFor(code, language);
    final existing = _entries.remove(key);
    if (existing != null) {
      _entries[key] = existing;
      return existing.tokens == null
          ? existing.future
          : SynchronousFuture(existing.tokens!);
    }
    // Very large fences stay readable without retaining huge token trees.
    if (!_supported.contains(key.language) || code.length > 100000) {
      return SynchronousFuture([(text: code, scope: null)]);
    }
    final entry = _HighlightEntry();
    entry.future = compute(_parseCode, key, debugLabel: 'markdown-highlight')
        .then((tokens) {
          entry.tokens = tokens;
          return tokens;
        });
    _entries[key] = entry;
    while (_entries.length > capacity) {
      _entries.remove(_entries.keys.first);
    }
    return entry.future;
  }
}

List<CodeToken> _parseCode(CodeHighlightKey key) {
  final engine = Highlight();
  engine.registerLanguage(key.language, _grammar(key.language)!);
  if (const {'xml', 'javascript', 'typescript', 'css'}.contains(key.language)) {
    for (final name in ['xml', 'javascript', 'css']) {
      if (name != key.language) engine.registerLanguage(name, _grammar(name)!);
    }
  }
  final collector = _TokenCollector(key.language);
  engine.highlight(code: key.code, language: key.language).render(collector);
  return List.unmodifiable(collector.tokens);
}

class _TokenCollector implements HighlightRenderer {
  _TokenCollector(this.language);
  final String language;
  static final _exceptions = RegExp(
    r'\b(?:[A-Z]\w*(?:Error|Exception)|Error|Exception)\b',
  );
  final tokens = <CodeToken>[];
  final _scopes = <String?>[];
  @override
  void addText(String text) {
    final scope = _scopes.lastOrNull;
    if (language != 'python' || scope != null) {
      tokens.add((text: text, scope: scope));
      return;
    }
    // Python's grammar leaves exception names unscoped. Infer their naming
    // convention only in plain program text, never in strings or comments.
    var cursor = 0;
    for (final match in _exceptions.allMatches(text)) {
      if (cursor < match.start) {
        tokens.add((text: text.substring(cursor, match.start), scope: null));
      }
      tokens.add((text: match[0]!, scope: 'type'));
      cursor = match.end;
    }
    if (cursor < text.length) {
      tokens.add((text: text.substring(cursor), scope: null));
    }
  }

  @override
  void openNode(DataNode node) => _scopes.add(node.scope ?? _scopes.lastOrNull);
  @override
  void closeNode(DataNode node) => _scopes.removeLast();
}

/// The renderer knows when a fence closes; wrappers keep their existing API.
class MarkdownCodeFence extends InheritedWidget {
  const MarkdownCodeFence({
    super.key,
    required this.isStreaming,
    required super.child,
  });
  final bool isStreaming;
  static bool streamingOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<MarkdownCodeFence>()
          ?.isStreaming ??
      false;
  @override
  bool updateShouldNotify(MarkdownCodeFence oldWidget) =>
      oldWidget.isStreaming != isStreaming;
}

class _HighlightEntry {
  late final Future<List<CodeToken>> future;
  List<CodeToken>? tokens;
}
