// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/database/database.dart' show Message;
import '../../../../l10n/app_localizations.dart';
import '../../../hermes/hermes_missed_messages.dart';
import '../../../hermes/hermes_missed_messages_provider.dart';

/// Keeps hidden replies at the same reading boundary as their visible parent.
Map<int, Set<int>> hermesMissedMessageAnchors(
  Iterable<int> sourceMessageIds,
  Iterable<int> visibleMessageIds,
) {
  final visible = visibleMessageIds.toSet();
  final anchors = <int, Set<int>>{
    0: {0},
  };
  var boundary = 0;
  for (final id in sourceMessageIds) {
    if (visible.contains(id)) boundary = id;
    anchors.putIfAbsent(boundary, () => <int>{}).add(id);
  }
  return anchors;
}

/// A permanent, quiet break in this device's Hermes transcript.
class HermesMissedMessagesDivider extends StatelessWidget {
  const HermesMissedMessagesDivider({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final label = AppLocalizations.of(context)!.hermesMissedMessages(count);
    return Semantics(
      container: true,
      label: label,
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.m),
          child: Row(
            children: [
              const Expanded(child: Divider()),
              Flexible(
                flex: 8,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                ),
              ),
              const Expanded(child: Divider()),
            ],
          ),
        ),
      ),
    );
  }
}

/// Mount immediately after the named message; zero is the start of history.
/// Shared stream ownership keeps all mounted boundaries on one saved snapshot.
class HermesMissedMessagesAtBoundary extends ConsumerStatefulWidget {
  const HermesMissedMessagesAtBoundary({
    super.key,
    required this.conversationId,
    required this.afterMessageId,
    this.afterMessageIds = const {},
  });

  HermesMissedMessagesAtBoundary.after({
    super.key,
    required Message message,
    required Map<int, Set<int>> anchors,
  }) : conversationId = message.conversationId,
       afterMessageId = message.id,
       afterMessageIds = anchors[message.id] ?? const {};

  HermesMissedMessagesAtBoundary.start({
    super.key,
    required Message message,
    required Map<int, Set<int>> anchors,
  }) : conversationId = message.conversationId,
       afterMessageId = 0,
       afterMessageIds = anchors[0] ?? const {};

  final int conversationId;
  final int afterMessageId;

  /// Hidden transcript rows may share this same visible reading boundary.
  final Set<int> afterMessageIds;

  @override
  ConsumerState<HermesMissedMessagesAtBoundary> createState() =>
      _HermesMissedMessagesAtBoundaryState();
}

class _HermesMissedMessagesAtBoundaryState
    extends ConsumerState<HermesMissedMessagesAtBoundary> {
  ScrollPosition? _position;
  List<HermesMissedMessagesNotice> _notices = const [];
  final Set<String> _reported = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (identical(position, _position)) return;
    _position?.removeListener(_checkVisible);
    _position = position;
    _position?.addListener(_checkVisible);
  }

  @override
  void didUpdateWidget(HermesMissedMessagesAtBoundary oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conversationId != widget.conversationId) _reported.clear();
  }

  @override
  void dispose() {
    _position?.removeListener(_checkVisible);
    super.dispose();
  }

  void _checkVisible() {
    final conversationId = widget.conversationId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          widget.conversationId != conversationId ||
          !TickerMode.valuesOf(context).enabled) {
        return;
      }
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.hasSize) return;
      final bounds = box.localToGlobal(Offset.zero) & box.size;
      final RenderObject? viewport = RenderAbstractViewport.maybeOf(box);
      final visible = viewport is RenderBox
          ? viewport.localToGlobal(Offset.zero) & viewport.size
          : Offset.zero & MediaQuery.sizeOf(context);
      // Lazy lists may build a row before it is visible. Such a row still
      // accumulates counts until the reader actually reaches its boundary.
      if (!bounds.overlaps(visible)) return;
      final markShown = ref.read(hermesMarkMissedMessagesShownProvider);
      for (final notice in _notices) {
        final report = '${notice.id}:${notice.messageCount}';
        if (_reported.add(report)) markShown(conversationId, notice);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(
      hermesMissedMessagesProvider(widget.conversationId),
    );
    if (state.isLoading || state.hasError) _reported.clear();
    _notices = state.isLoading || state.hasError
        ? const []
        : state.value
                  ?.where(
                    (notice) =>
                        notice.afterMessageId == widget.afterMessageId ||
                        widget.afterMessageIds.contains(notice.afterMessageId),
                  )
                  .toList() ??
              const [];
    if (_notices.isEmpty) return const SizedBox.shrink();
    _checkVisible();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final notice in _notices)
          HermesMissedMessagesDivider(
            key: ValueKey(notice.id),
            count: notice.messageCount,
          ),
      ],
    );
  }
}
