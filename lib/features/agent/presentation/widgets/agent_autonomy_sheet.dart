// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../data/providers/agent_chat_settings_provider.dart';
import '../../data/providers/runtime_chat_settings_load_provider.dart';
import '../../domain/agent_chat_settings.dart';
import '../../domain/agent_permission.dart';
import 'agent_chat_settings_sheet.dart';
import 'agent_autonomy_selector.dart';

/// Opens the per-chat autonomy sheet.
///
/// With a null [conversationId] (a brand-new chat) the choice is held as the
/// composer's pending mode and stored when the chat is created.
Future<void> showAgentAutonomySheet(
  BuildContext context, {
  required int? conversationId,
}) => showAppSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (_) => AgentAutonomySheet(conversationId: conversationId),
);

/// Chooses how much the agent does on its own in one chat.
class AgentAutonomySheet extends ConsumerStatefulWidget {
  /// Creates the sheet for [conversationId], or for a new chat when null.
  const AgentAutonomySheet({super.key, required this.conversationId});

  /// The chat to change, or null for a chat without a conversation record.
  final int? conversationId;

  @override
  ConsumerState<AgentAutonomySheet> createState() => _AgentAutonomySheetState();
}

class _AgentAutonomySheetState extends ConsumerState<AgentAutonomySheet> {
  AgentChatSettingsOverride? _override;
  bool _saving = false;

  bool get _isPending => widget.conversationId == null;

  @override
  void didUpdateWidget(AgentAutonomySheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conversationId != widget.conversationId) _override = null;
  }

  Future<void> _select(AgentAutonomyMode? mode) async {
    if (_isPending) {
      ref.read(pendingAgentAutonomyProvider.notifier).state = mode;
      return;
    }
    final current =
        _override ??
        ref.read(runtimeChatSettingsLoadProvider(widget.conversationId!)).value;
    if (_saving || current == null) return;
    final l10n = AppLocalizations.of(context)!;
    final next = current.copyWith(autonomy: mode, clearAutonomy: mode == null);
    setState(() => _saving = true);
    try {
      await ref
          .read(conversationRepositoryProvider)
          .updateAgentSettings(
            widget.conversationId!,
            next.isEmpty ? null : jsonEncode(next.toJson()),
          );
      if (!mounted) return;
      ref.invalidate(conversationProvider(widget.conversationId!));
      setState(() => _override = next);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.settingsPersistFailed,
        fields: {
          'phase': LogValue.token('agent_autonomy_override'),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final defaultMode = ref.watch(agentChatSettingsProvider).autonomy;
    if (!_isPending) {
      ref.listen(runtimeChatSettingsLoadProvider(widget.conversationId!), (
        _,
        next,
      ) {
        if (next.isLoading) _override = null;
      });
    }
    final stored = _isPending
        ? null
        : ref.watch(runtimeChatSettingsLoadProvider(widget.conversationId!));
    final override =
        _override ?? (stored?.isLoading == true ? null : stored?.value);
    final loaded = _isPending || override != null;
    final chosen = _isPending
        ? ref.watch(pendingAgentAutonomyProvider)
        : override?.autonomy;
    final effective = chosen ?? defaultMode;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.l,
          AppSpacing.l,
          AppSpacing.l,
        ),
        child: Column(
          key: const ValueKey('agent.autonomy.sheet'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.s),
                    child: Semantics(
                      header: true,
                      child: _WordSafeTitle(
                        l10n.agentAutonomyPermissionsTitle,
                        style: AppTypography.screenTitle.copyWith(
                          color: chroma.textPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Interactive(
                  style: InteractiveStyle.icon,
                  size: const Size.square(44),
                  onTap: () => Navigator.maybePop(context),
                  semanticLabel: l10n.close,
                  child: const Icon(AppIcons.close, size: 18),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s),
            _EffectiveModeLine(
              mode: effective,
              note: _isPending
                  ? l10n.agentAutonomyAppliesFirstMessage
                  : l10n.agentAutonomyAppliesNextStep,
            ),
            const SizedBox(height: AppSpacing.l),
            if (stored?.hasError == true)
              stored!.view(
                data: (_) => const SizedBox.shrink(),
                event: LogEvents.uiSectionUnavailable,
                style: AsyncErrorStyle.panel,
                onRetry: () => ref.invalidate(
                  runtimeChatSettingsLoadProvider(widget.conversationId!),
                ),
              )
            else if (!loaded)
              const Padding(
                padding: EdgeInsets.all(AppSpacing.xl),
                child: Center(child: CircularProgressIndicator()),
              )
            else
              AgentAutonomySelector(
                value: chosen,
                runtimeV2: true,
                allowDefault: true,
                defaultMode: defaultMode,
                onChanged: _select,
              ),
            const SizedBox(height: AppSpacing.m),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: AppSpacing.s,
              children: [
                Text(
                  '${l10n.agentAutonomyDefaultForNewChats}: '
                  '${agentAutonomyLabel(l10n, defaultMode)}',
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
                TextButton(
                  key: const ValueKey('agent.autonomy.changeDefault'),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.m,
                    ),
                  ),
                  onPressed: () => Navigator.push(
                    context,
                    platformPageRoute(
                      builder: (_) => const AgentChatSettingsScreen(),
                    ),
                  ),
                  child: Text(l10n.agentAutonomyChangeDefault),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// "This chat: Semi-autonomous" plus when a change takes effect.
class _EffectiveModeLine extends StatelessWidget {
  const _EffectiveModeLine({required this.mode, required this.note});

  final AgentAutonomyMode mode;
  final String note;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                agentAutonomyIcon(mode),
                size: 16,
                color: chroma.textSecondary,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  l10n.agentAutonomyThisChat(agentAutonomyLabel(l10n, mode)),
                  style: AppTypography.controlValue.copyWith(
                    color: chroma.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            note,
            style: AppTypography.supporting.copyWith(
              color: chroma.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

/// A title that wraps between words but never inside one: when a single long
/// word (a German compound at large text) cannot fit the line, the title is
/// scaled down just enough to keep that word whole.
class _WordSafeTitle extends StatelessWidget {
  const _WordSafeTitle(this.text, {required this.style});

  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final scaler = MediaQuery.textScalerOf(context);
        final direction = Directionality.of(context);
        var longest = 0.0;
        for (final word in text.split(RegExp(r'\s+'))) {
          final painter = TextPainter(
            text: TextSpan(text: word, style: style),
            textDirection: direction,
            textScaler: scaler,
            maxLines: 1,
          )..layout();
          longest = math.max(longest, painter.width);
          painter.dispose();
        }
        final fontSize = style.fontSize!;
        final fits = longest <= constraints.maxWidth || longest == 0;
        return Text(
          text,
          style: style,
          textScaler: fits
              ? scaler
              : TextScaler.linear(
                  scaler.scale(fontSize) /
                      fontSize *
                      constraints.maxWidth /
                      longest,
                ),
        );
      },
    );
  }
}
