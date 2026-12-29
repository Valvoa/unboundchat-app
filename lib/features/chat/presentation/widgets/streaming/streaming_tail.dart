// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:markdown/markdown.dart' as md;

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/typography.dart';
import '../bubbles/text_bubble.dart';
import '../message_text_direction.dart';
import 'pixel_cursor.dart';

/// Renders finished blocks through the regular markdown renderer. Only the
/// unfinished tail changes as tokens arrive.
class StreamingTail extends StatefulWidget {
  const StreamingTail({required this.content, this.now, super.key});

  final String content;

  /// Clock override for deterministic arrival and fade tests.
  @visibleForTesting
  final DateTime Function()? now;

  @override
  State<StreamingTail> createState() => _StreamingTailState();
}

typedef _BirthRun = ({int start, DateTime bornAt});

class _StreamingTailState extends State<StreamingTail>
    with SingleTickerProviderStateMixin {
  late final Ticker _fadeTicker = createTicker((_) {
    if (_runs.isEmpty ||
        _runs.every(
          (run) => _now.difference(run.bornAt) >= AppMotionFx.wordFade,
        )) {
      _fadeTicker.stop();
    }
    if (mounted) _tailTick.value++;
  });
  final ValueNotifier<int> _tailTick = ValueNotifier(0);
  final List<_BirthRun> _runs = [];
  final List<String> _completed = [];
  final List<Widget> _completedWidgets = [];
  String _tail = '';
  bool _initialized = false;
  DateTime get _now => widget.now?.call() ?? DateTime.now();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      _accept(widget.content);
    }
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant StreamingTail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.content != widget.content) _accept(widget.content);
    _syncTicker();
  }

  void _accept(String content) {
    final (completed, rawTail) = _splitBlocks(content);
    var shared = 0;
    while (shared < completed.length &&
        shared < _completed.length &&
        completed[shared] == _completed[shared]) {
      shared++;
    }
    _completed.removeRange(shared, _completed.length);
    _completedWidgets.removeRange(shared, _completedWidgets.length);
    for (var i = shared; i < completed.length; i++) {
      _completed.add(completed[i]);
      _completedWidgets.add(
        TextBubble.content(
          key: ValueKey('stream-block-$i'),
          content: completed[i],
          isUser: false,
          freshArrival: true,
        ),
      );
    }

    final visible = _projectTail(rawTail);
    final oldTail = _tail;
    if (!visible.startsWith(oldTail)) _runs.clear();
    final suffixStart = _runs.isEmpty ? 0 : oldTail.length;
    _tail = visible;
    if (suffixStart < visible.length) {
      // Arrival offsets keep old letters stable, including scripts without spaces.
      final suffix = visible.substring(suffixStart);
      for (final part in RegExp(r'\s+|\S+\s*').allMatches(suffix)) {
        _runs.add((start: suffixStart + part.start, bornAt: _now));
      }
    }
    _tailTick.value++;
    if (mounted) _syncTicker();
  }

  void _syncTicker() {
    if (!mounted || AppMotion.reduce(context) || _runs.isEmpty) {
      _fadeTicker.stop();
      return;
    }
    final active = _runs.any(
      (run) => _now.difference(run.bornAt) < AppMotionFx.wordFade,
    );
    if (active && !_fadeTicker.isActive) _fadeTicker.start();
    if (!active) _fadeTicker.stop();
  }

  @override
  void dispose() {
    _fadeTicker.dispose();
    _tailTick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = AppTypography.chatBody.copyWith(
      color: context.chroma.textPrimary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final block in _completedWidgets) ...[
          block,
          const SizedBox(height: 10),
        ],
        if (_tail.isNotEmpty)
          ValueListenableBuilder<int>(
            valueListenable: _tailTick,
            builder: (context, _, _) => Text.rich(
              TextSpan(
                children: [
                  for (var i = 0; i < _runs.length; i++)
                    TextSpan(
                      text: _tail.substring(
                        _runs[i].start,
                        i + 1 < _runs.length
                            ? _runs[i + 1].start
                            : _tail.length,
                      ),
                      style: _runStyle(_runs[i], _now, context),
                    ),
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Directionality(
                      textDirection: messageTextDirection(_tail),
                      child: const SizedBox(
                        width: 0,
                        height: 22,
                        child: OverflowBox(
                          alignment: AlignmentDirectional.centerStart,
                          minWidth: 20,
                          maxWidth: 20,
                          minHeight: 22,
                          maxHeight: 22,
                          child: StreamingCursor(),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              // The trailing cursor is decoration, not a spoken placeholder.
              semanticsLabel: _tail,
              style: style,
              textDirection: messageTextDirection(_tail),
              textAlign: TextAlign.start,
            ),
          ),
      ],
    );
  }

  TextStyle _runStyle(_BirthRun run, DateTime now, BuildContext context) {
    final progress = streamingWordProgress(
      now.difference(run.bornAt),
      reduced: AppMotion.reduce(context),
    );
    return AppTypography.chatBody.copyWith(
      foreground: Paint()
        ..color = Color.lerp(
          context.chroma.accentInk,
          context.chroma.textPrimary,
          progress,
        )!.withValues(alpha: progress)
        ..maskFilter = progress >= 1 || AppMotion.reduce(context)
            ? null
            : MaskFilter.blur(BlurStyle.normal, 3 * (1 - progress)),
    );
  }
}

(List<String>, String) _splitBlocks(String content) {
  final completed = <String>[];
  final lines = content.split('\n');
  final current = StringBuffer();
  var inFence = false;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final fence = line.trimLeft().startsWith(
      String.fromCharCodes([96, 96, 96]),
    );
    if (current.isNotEmpty) current.write('\n');
    current.write(line);
    if (fence) {
      inFence = !inFence;
      if (!inFence) {
        completed.add(current.toString().trim());
        current.clear();
      }
    } else if (!inFence && line.isEmpty && i > 0 && i < lines.length - 1) {
      final block = current.toString().trim();
      if (block.isNotEmpty) completed.add(block);
      current.clear();
    }
  }
  return (completed, current.toString());
}

/// Fade progress for a word born from the real token stream.
double streamingWordProgress(Duration age, {required bool reduced}) {
  if (reduced) return 1;
  return AppMotion.easeOut.transform(
    (age.inMilliseconds / AppMotionFx.wordFade.inMilliseconds).clamp(0.0, 1.0),
  );
}

// Parse the unfinished inline text without trimming: whitespace and literal
// punctuation belong to the arrival offsets just as much as letters do.
String _projectTail(String source) {
  final nodes = md.Document(
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: false,
  ).parseInline(source);
  String text(md.Node node) {
    if (node is md.Element) {
      if (node.tag == 'img') return node.attributes['alt'] ?? '';
      if (node.tag == 'br') return '\n';
      return (node.children ?? const <md.Node>[]).map(text).join();
    }
    return node.textContent;
  }

  return nodes.map(text).join();
}
