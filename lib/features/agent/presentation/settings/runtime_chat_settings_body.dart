// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_toggle_row.dart';
import '../../../ssh/presentation/ssh_grant_section.dart';
import '../../data/providers/agent_chat_settings_provider.dart';
import '../../data/providers/runtime_chat_settings_load_provider.dart';
import '../../domain/agent_chat_settings.dart';
import '../../domain/agent_permission.dart';
import '../widgets/agent_autonomy_selector.dart';
import 'runtime_settings_card_note.dart';

/// Per-chat agent settings (refinement §2c).
///
/// Only what belongs to one chat and is not already in the composer: Private
/// chat, the permission mode and SSH access. Effort, memory scope, the
/// memory-write switch, chat skills, the persona voice and "Clear overrides"
/// are gone.
class RuntimeChatSettingsBody extends ConsumerStatefulWidget {
  /// Creates the body for [conversationId].
  const RuntimeChatSettingsBody({
    super.key,
    required this.conversationId,
    this.header,
    this.shrinkWrap = false,
  });

  /// The chat whose `agentSettings` override is edited.
  final int conversationId;

  /// Optional header (the sheet title row).
  final Widget? header;

  /// Size to content, for use inside a modal sheet.
  final bool shrinkWrap;

  /// Key of the Private chat switch row.
  static const privateChatKey = ValueKey('runtimeSettings.chat.private');

  @override
  ConsumerState<RuntimeChatSettingsBody> createState() =>
      _RuntimeChatSettingsBodyState();
}

class _RuntimeChatSettingsBodyState
    extends ConsumerState<RuntimeChatSettingsBody> {
  AgentChatSettingsOverride? _override;

  /// Writes run one after another; each re-reads the stored override so keys
  /// this screen does not show (SSH trust, active target) are never dropped.
  Future<void> _tail = Future<void>.value();

  @override
  void didUpdateWidget(RuntimeChatSettingsBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conversationId != widget.conversationId) _override = null;
  }

  Future<void> _write(
    AgentChatSettingsOverride Function(AgentChatSettingsOverride current)
    edit, {
    required bool Function() isLatest,
  }) async {
    final repository = ref.read(conversationRepositoryProvider);
    final conversation = await repository.getConversation(
      widget.conversationId,
    );
    final next = edit(
      AgentChatSettingsOverride.decode(conversation?.agentSettings),
    );
    await repository.updateAgentSettings(
      widget.conversationId,
      next.isEmpty ? null : jsonEncode(next.toJson()),
    );
    // A queued newer write will refresh readers after its own commit.
    if (mounted && isLatest()) {
      ref.invalidate(conversationProvider(widget.conversationId));
    }
  }

  void _change(
    AgentChatSettingsOverride Function(AgentChatSettingsOverride current) edit,
  ) {
    final current =
        _override ??
        ref.read(runtimeChatSettingsLoadProvider(widget.conversationId)).value;
    if (current == null) return;
    setState(() => _override = edit(current));
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    runDetachedAction(
      event: LogEvents.agentRuntimeSettingsChatPersistFailed,
      within: InteractionBudgets.storage,
      action: () async {
        try {
          await previous;
          await _write(edit, isLatest: () => identical(_tail, done.future));
        } catch (error) {
          if (mounted) {
            final l10n = AppLocalizations.of(context)!;
            AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
            // Show what is actually stored again.
            setState(() => _override = null);
            ref.invalidate(
              runtimeChatSettingsLoadProvider(widget.conversationId),
            );
          }
          rethrow;
        } finally {
          done.complete();
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    ref.listen(runtimeChatSettingsLoadProvider(widget.conversationId), (
      _,
      next,
    ) {
      // A repository/account reload retires the optimistic local projection.
      if (next.isLoading) _override = null;
    });
    final stored = ref.watch(
      runtimeChatSettingsLoadProvider(widget.conversationId),
    );
    final override = _override ?? (stored.isLoading ? null : stored.value);
    final defaultMode = ref.watch(
      agentChatSettingsProvider.select((settings) => settings.autonomy),
    );
    return ListView(
      shrinkWrap: widget.shrinkWrap,
      padding: EdgeInsets.only(
        bottom: AppSpacing.xl + MediaQuery.of(context).padding.bottom,
      ),
      children: [
        ?widget.header,
        if (stored.hasError)
          stored.view(
            data: (_) => const SizedBox.shrink(),
            event: LogEvents.uiSectionUnavailable,
            style: AsyncErrorStyle.panel,
            onRetry: () => ref.invalidate(
              runtimeChatSettingsLoadProvider(widget.conversationId),
            ),
          )
        else if (override == null)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.xl),
            child: Center(
              child: CircularProgressIndicator(color: context.chroma.accent),
            ),
          )
        else ...[
          const SizedBox(height: AppSpacing.l),
          SettingsCard(
            children: [
              SettingsToggleRow(
                key: RuntimeChatSettingsBody.privateChatKey,
                icon: AppIcons.visibilityOffOutlined,
                title: l10n.runtimeSettingsPrivateChatTitle,
                subtitle: l10n.runtimeSettingsPrivateChatSubtitle,
                value: override.privateChat ?? false,
                onChanged: (value) => _change(
                  (current) => value
                      ? current.copyWith(privateChat: true)
                      : current.copyWith(clearPrivateChat: true),
                ),
              ),
              RuntimeSettingsCardNote(l10n.runtimeSettingsPrivateChatBody),
            ],
          ),
          SectionHeader(label: l10n.runtimeSettingsThisChatPermissionSection),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: AgentAutonomySelector(
              value: override.autonomy,
              allowDefault: true,
              defaultMode: defaultMode,
              onChanged: (AgentAutonomyMode? mode) => _change(
                (current) => current.copyWith(
                  autonomy: mode,
                  clearAutonomy: mode == null,
                ),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: SshGrantSection(conversationId: widget.conversationId),
          ),
        ],
      ],
    );
  }
}
