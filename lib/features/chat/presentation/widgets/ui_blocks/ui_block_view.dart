// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../../shared/widgets/async_value_view.dart';
import '../../../../../core/database/database.dart' show Message;
import '../../../data/providers/ui_block_state_provider.dart';
import '../../../domain/ui_blocks/ui_block_state.dart';
import '../../../domain/ui_blocks/ui_block_base.dart';
import '../../../domain/ui_blocks/ui_block_invalid.dart';
import 'ui_block_widgets.g.dart';
import '../../../domain/ui_blocks/types/dayplan/dayplan.dart';
import 'types/dayplan/ui_dayplan.dart' show UiDayplan;
import 'ui_block_render_args.dart';
import '../../../domain/ui_blocks/ui_block_registry.g.dart';
import 'ui_block_unavailable.dart';
import 'ui_table_fallback.dart';

/// The registered native catalog; model strings never become executable UI.
class UiBlockView extends StatelessWidget {
  const UiBlockView({
    super.key,
    required this.block,
    this.onSend,
    this.messageId,
    this.stateKey,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
    this.sourceLanguage = 'ui',
  });
  final int? messageId;
  final String? stateKey;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  final UiBlock block;
  final String sourceLanguage;
  final Future<bool> Function(String text)? onSend;

  @override
  Widget build(BuildContext context) {
    if (messageId != null &&
        stateKey != null &&
        uiBlockDefinitions.any(
          (entry) => entry.hasLocalState && entry.accepts(block),
        )) {
      return _SavedUiBlock(view: this);
    }
    final value = block;
    if (value is UiDayplanBlock && value.date == null && messageId != null) {
      return _ReceivedDayplan(view: this, block: value);
    }
    if (value is UiBlockInvalid) {
      final preview = value.tablePreview;
      return preview == null
          ? UiBlockUnavailable(source: value.source, language: sourceLanguage)
          : UiTableFallback(
              table: preview,
              source: value.source,
              language: sourceLanguage,
            );
    }
    final definition = uiBlockDefinitions.firstWhere(
      (entry) => entry.accepts(value),
    );
    return uiBlockWidgetBuilders[definition.type]!(
      UiBlockRenderArgs(
        block: value,
        onSend: onSend,
        initialState: initialState,
        onChanged: onChanged,
        enabled: enabled,
      ),
    );
  }
}

class _SavedUiBlock extends ConsumerWidget {
  const _SavedUiBlock({required this.view});
  final UiBlockView view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final writer = ref.watch(uiBlockStateWriterProvider);
    final row = ref.watch(uiBlockStateProvider(view.messageId!));
    Widget render(Message? message) {
      final ready = message != null && writer.current;
      final saved = UiBlockState.decode(message?.uiBlockState)[view.stateKey];
      return UiBlockView(
        key: ValueKey((writer, ready, message?.syncId)),
        block: view.block,
        sourceLanguage: view.sourceLanguage,
        onSend: ready ? view.onSend : null,
        enabled: ready,
        initialState: UiBlockState.validate(view.block, saved),
        onChanged: (value) =>
            writer.save(view.messageId!, view.stateKey!, value),
      );
    }

    return row.view(
      data: render,
      loading: () => render(null),
      event: uiBlockStateLoadFailedEvent,
      onRetry: () => ref.invalidate(uiBlockStateProvider(view.messageId!)),
    );
  }
}

// Hermes and ordinary saved answers both carry the local Message ID through
// TextBubble -> UiAwareMarkdown. Reuse that scoped read instead of a global
// message cache; other block types never pay for the timestamp lookup.
class _ReceivedDayplan extends ConsumerWidget {
  const _ReceivedDayplan({required this.view, required this.block});
  final UiBlockView view;
  final UiDayplanBlock block;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = ref.watch(uiBlockStateProvider(view.messageId!));
    Widget render(Message? message) => UiDayplan(
      block: block,
      enabled: view.enabled,
      receivedAt: message?.createdAt,
    );
    return row.view(
      data: render,
      loading: () => render(null),
      event: uiBlockStateLoadFailedEvent,
      degradedInstead: () => render(null),
      degradedBecause: 'itinerary_stays_readable_without_verified_receive_time',
    );
  }
}
