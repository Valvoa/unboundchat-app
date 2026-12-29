// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter/widgets.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';

import 'perf_fixtures.dart';

const rowsReadDefinition =
    'Rows returned through Drift SELECT boundary; not SQLite rows scanned or pages read.';

/// Counts only successful SELECT completions. Setup is excluded by resetting
/// after schema creation and seed readback. No SQL or arguments enter reports.
/// A join may belong to both breakdowns; totals count it only once.
class PerfQueries extends QueryInterceptor {
  final _counts = <String, int>{};
  static const _keys = [
    'selects',
    'rowsRead',
    'messageSelects',
    'messageRowsRead',
    'attachmentSelects',
    'attachmentRowsRead',
  ];
  Map<String, int> snapshot() => {for (final k in _keys) k: _counts[k] ?? 0};
  void reset() => _counts.clear();
  void _add(String key, int n) => _counts[key] = (_counts[key] ?? 0) + n;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    _add('selects', 1);
    _add('rowsRead', result.length);
    for (final table in {
      'messages': 'message',
      'attachments': 'attachment',
    }.entries) {
      if (RegExp(
        '\\b(?:FROM|JOIN)\\s+"?${table.key}"?\\b',
        caseSensitive: false,
      ).hasMatch(statement)) {
        _add('${table.value}Selects', 1);
        _add('${table.value}RowsRead', result.length);
      }
    }
    return result;
  }
}

/// Counts actual element builds under [root]. Identity, not Flutter's
/// debug-print-dependent builtOnce flag, separates first builds from updates.
/// Reset starts a new phase but retains identities until disposal.
class PerfBuilds {
  PerfBuilds(
    this.root, {
    this.types = const {
      ChatMessageList,
      AnimatedMessageBubble,
      StreamingIndicator,
    },
  });
  final GlobalKey root;
  final Set<Type> types;
  final Set<Element> _seen = Set.identity();
  final Map<String, Map<String, int>> _counts = {};
  void Function(Element, bool)? _previous;
  bool _installed = false;

  void install() {
    if (_installed) throw StateError('Build counter already installed');
    _previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = _onBuild;
    _installed = true;
  }

  void _onBuild(Element element, bool builtOnce) {
    _previous?.call(element, builtOnce);
    if (!types.contains(element.widget.runtimeType)) return;
    var inside = element.widget.key == root;
    element.visitAncestorElements((ancestor) {
      if (ancestor.widget.key == root) inside = true;
      return !inside;
    });
    if (!inside) return;
    final kind = _seen.add(element) ? 'mount' : 'update';
    final counts = _counts.putIfAbsent(
      element.widget.runtimeType.toString(),
      () => {'mount': 0, 'update': 0},
    );
    counts[kind] = counts[kind]! + 1;
  }

  Map<String, Map<String, int>> snapshot() => {
    for (final type in types)
      type.toString(): Map.of(
        _counts[type.toString()] ?? {'mount': 0, 'update': 0},
      ),
  };
  void reset() => _counts.clear();
  void dispose() {
    if (_installed) debugOnRebuildDirtyWidget = _previous;
    _installed = false;
    _seen.clear();
  }
}

Map<String, Object> perfReport(
  PerfFixture fixture,
  String phase,
  Map<String, int> queries,
  Map<String, Map<String, int>> builds, {
  Map<String, Object>? timing,
}) => {
  'schema': 'unboundchat.offline-perf.v1',
  'fixture': fixture.name,
  'dimensions': {
    'conversations': fixture.conversations,
    'messagesPerConversation': fixture.messagesPerConversation,
    'messages': fixture.messageTotal,
    'attachmentsPerUserMessage': fixture.attachmentsPerUser,
    'attachments': fixture.attachmentTotal,
  },
  'phase': phase,
  'environment': {
    'viewport': [1000, 800],
    'devicePixelRatio': 1,
    'theme': 'AppTheme.light',
    'locale': 'en',
    'desktopLayout': true,
    'reducedMotion': true,
    'textScale': 1,
    'chatClockUtc': '2026-01-02T12:00:00Z',
    'streamUpdates': 10,
    'updateIntervalMs': 120,
    'attachments': 'synthetic document metadata; no file decoding',
  },
  'rowsReadDefinition': rowsReadDefinition,
  'queries': queries,
  'builds': builds,
  'timing': timing ?? const <String, Object>{},
  'fileBytesCopied': 0,
};
