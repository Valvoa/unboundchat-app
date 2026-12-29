// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/scheduler.dart';

import '../../../../../core/utils/markdown_normalizer.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../domain/ui_blocks/ui_message_segments.dart';
import 'text_bubble_markdown_cleanup.dart';

/// Pure display preparation, shared by saved rows and their idle warmer.
String processMessageMarkdown(String source) {
  final safe = Utf16Sanitizer.prepareForTextLayout(source);
  final normalized = normalizeMarkdownForRendering(safe);
  final withLinks = replaceOutsideMarkdownCode(
    prepareSourceMarkdown(normalized),
    _bareUrl,
    (match) {
      final url = match[1]!.replaceAll(_trailingPunctuation, '');
      return '[$url]($url)';
    },
  );
  return cleanBrokenMarkdownLinks(withLinks);
}

final _bareUrl = RegExp(
  r'(?<!\]\()(https?://[^\s\[\]<>\)]+)',
  caseSensitive: false,
);
final _trailingPunctuation = RegExp(r'[.,;:!?]+$');

/// Session-only LRU. No widgets, contexts, or persisted user text are retained.
///
/// The hash makes lookup cheap; exact source comparison also fences collisions.
/// Both source and result are charged as UTF-16, plus entry overhead. Oversize
/// messages still render normally, but cannot displace the whole loaded page.
class ProcessedMarkdownCache {
  ProcessedMarkdownCache({
    this.maxEntries = 512,
    this.maxBytes = 4 * 1024 * 1024,
    String Function(String)? process,
  }) : _process = process ?? processMessageMarkdown;

  static final shared = ProcessedMarkdownCache();
  final int maxEntries;
  final int maxBytes;
  final String Function(String) _process;
  final _entries = <(int?, int, int), _PreparedMarkdown>{};
  int _bytes = 0;

  int get length => _entries.length;
  int get bytes => _bytes;

  String get(int? messageId, String source) {
    final key = (messageId, source.hashCode, source.length);
    final hit = _entries.remove(key);
    if (hit != null) {
      _bytes -= hit.bytes;
      if (hit.source == source) {
        _entries[key] = hit;
        _bytes += hit.bytes;
        return hit.result;
      }
    }
    final result = _process(source);
    final entry = _PreparedMarkdown(source, result);
    if (maxEntries <= 0 || entry.bytes > maxBytes) return result;
    while (_entries.isNotEmpty &&
        (_entries.length >= maxEntries || _bytes + entry.bytes > maxBytes)) {
      _bytes -= _entries.remove(_entries.keys.first)!.bytes;
    }
    _entries[key] = entry;
    _bytes += entry.bytes;
    return result;
  }

  void clear() {
    _entries.clear();
    _bytes = 0;
  }
}

class _PreparedMarkdown {
  const _PreparedMarkdown(this.source, this.result);
  final String source;
  final String result;
  int get bytes => 2 * (source.length + result.length) + 96;
}

/// One owner per transcript. Replacing a page drops queued work for the old one.
/// Idle tasks yield after at most four sources or two milliseconds. A single
/// large message is indivisible, so it may exceed that soft time slice.
class MarkdownPageWarmer {
  MarkdownPageWarmer({ProcessedMarkdownCache? cache})
    : _cache = cache ?? ProcessedMarkdownCache.shared;

  final ProcessedMarkdownCache _cache;
  Iterator<(int, String)>? _pending;
  bool _scheduled = false;
  Timer? _idleTimer;

  void replace(Iterable<(int, String)> page) {
    _pending = page.iterator;
    _schedule();
  }

  void dispose() {
    _pending = null;
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  void _schedule() {
    if (_scheduled || _pending == null) return;
    _scheduled = true;
    final binding = SchedulerBinding.instance;
    binding.addPostFrameCallback((_) {
      if (_pending == null) return;
      // Use Flutter's idle-priority policy, but own the timer. scheduleTask's
      // global queue cannot be cancelled on disposal and retries immediately
      // during animations, starving frames under a fake clock.
      _idleTimer = Timer(Duration.zero, () {
        _idleTimer = null;
        _scheduled = false;
        if (_pending == null) return;
        if (!binding.schedulingStrategy(
          priority: Priority.idle.value,
          scheduler: binding,
        )) {
          _schedule();
          return;
        }
        _chunk();
      });
      // Yield through a frame between chunks, including under a fake clock.
      binding.ensureVisualUpdate();
    });
    binding.ensureVisualUpdate();
  }

  void _chunk() {
    _scheduled = false;
    final pending = _pending;
    if (pending == null) return;
    final clock = Stopwatch()..start();
    for (var count = 0; count < 4; count++) {
      if (!pending.moveNext()) {
        _pending = null;
        return;
      }
      final (id, source) = pending.current;
      _cache.get(id, source);
      // UiAwareMarkdown repairs before splitting, then trims only blank edges.
      // Warm these same strings so UI-block prose also shares the cache.
      final repaired = Utf16Sanitizer.repair(source);
      final segments = splitUiSegments(repaired);
      if (segments.length == 1 && segments.single is UiMarkdownSegment) {
        if (repaired != source) _cache.get(id, repaired);
      } else {
        for (final segment in segments.whereType<UiMarkdownSegment>()) {
          if (segment.markdown.trim().isNotEmpty) {
            _cache.get(id, segment.markdown.replaceAll(_blankEdges, ''));
          }
        }
      }
      if (clock.elapsedMicroseconds >= 2000) break;
    }
    _schedule();
  }
}

final _blankEdges = RegExp(r'^(?:[^\S\n]*\n)+|(?:\n[^\S\n]*)+$');
