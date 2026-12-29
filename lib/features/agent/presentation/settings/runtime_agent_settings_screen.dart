// SPDX-License-Identifier: MIT
import '../../data/providers/agent_engagement_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../settings/presentation/widgets/settings_toggle_row.dart';
import '../../../chat/data/providers/web_search_settings_provider.dart';
import '../../data/providers/agent_chat_settings_provider.dart';
import '../../data/providers/agent_runtime_settings_provider.dart';
import '../../domain/runtime/runtime_settings.dart';
import '../widgets/agent_autonomy_selector.dart';
import 'runtime_settings_card_note.dart';
import 'runtime_signed_in_sites_card.dart';
import 'runtime_soul_editor_screen.dart';
import 'runtime_soul_store.dart';

// Settings can be mounted in both a sheet and a route. Share their ordering
// within this account, rather than letting each surface race a full snapshot.
final _runtimeSettingsWriteQueueProvider = Provider((ref) {
  ref.watch(localDataIdentityProvider);
  return _RuntimeSettingsWriteQueue();
});

class _RuntimeSettingsWriteQueue {
  Future<void> tail = Future<void>.value();
}

/// Settings → Agent (refinement §2c).
///
/// The whole global surface: identity (SOUL), default permission mode,
/// Memory, User profile, Background learning and signed-in sites. Everything
/// else the legacy Agent Mode defaults offered is gone.
class RuntimeAgentSettingsScreen extends StatelessWidget {
  /// Creates the screen.
  const RuntimeAgentSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.agentModeBadge,
      child: const RuntimeAgentSettingsBody(),
    );
  }
}

/// Scrollable content of [RuntimeAgentSettingsScreen], also used inside the
/// chat-header sheet before a chat exists.
class RuntimeAgentSettingsBody extends ConsumerStatefulWidget {
  /// Creates the body. [header] renders above the first section.
  const RuntimeAgentSettingsBody({
    super.key,
    this.header,
    this.shrinkWrap = false,
  });

  /// Optional header (the sheet title row).
  final Widget? header;

  /// Size to content, for use inside a modal sheet.
  final bool shrinkWrap;

  /// Key of the identity row.
  static const identityKey = ValueKey('runtimeSettings.identity');

  /// Key of the default permission mode row.
  static const permissionKey = ValueKey('runtimeSettings.permission');

  /// Key of the Memory switch row.
  static const memoryKey = ValueKey('runtimeSettings.memory');

  /// Key of the User profile switch row.
  static const userProfileKey = ValueKey('runtimeSettings.userProfile');

  /// Key of the Background learning switch row.
  static const learningKey = ValueKey('runtimeSettings.learning');

  /// Key of the search sources switch row.
  static const sourcesKey = ValueKey('runtimeSettings.sources');

  /// Key of the search images switch row.
  static const searchImagesKey = ValueKey('runtimeSettings.searchImages');

  @override
  ConsumerState<RuntimeAgentSettingsBody> createState() =>
      _RuntimeAgentSettingsBodyState();
}

class _RuntimeAgentSettingsBodyState
    extends ConsumerState<RuntimeAgentSettingsBody> {
  /// Switches stay inert until stored values load, so a quick tap can never
  /// write defaults over the user's saved choices.
  bool _runtimeLoaded = false;
  Object _runtimeOwner = Object();
  static int _runtimeOperation = 0;

  @override
  void initState() {
    super.initState();
    ref.read(agentEngagementProvider)('agent_settings_opened');
    ref.listenManual(localDataIdentityProvider, (_, _) {
      _runtimeOwner = Object();
    });
    _waitForRuntimeSettings();
  }

  Future<void> _waitForRuntimeSettings() async {
    final loaded = await boundedOr(
      Future<bool>.sync(() async {
        await ref.read(agentRuntimeSettingsProvider.notifier).waitForLoad();
        return true;
      }),
      fallback: false,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.agentRuntimeMemorySettingsLoadDegraded,
    );
    if (!mounted) return;
    setState(() => _runtimeLoaded = loaded);
    if (!loaded) {
      AppFeedback.warning(
        context,
        AppLocalizations.of(context)!.couldNotLoadThisSection,
      );
    }
  }

  void _updateRuntime(
    AgentRuntimeSettings Function(AgentRuntimeSettings current) change,
  ) {
    final queue = ref.read(_runtimeSettingsWriteQueueProvider);
    final previous = queue.tail;
    final done = Completer<void>();
    queue.tail = done.future;
    final owner = _runtimeOwner;
    final operation = ++_runtimeOperation;
    final timer = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiPrivacySettingsObserved,
      fields: {
        'action': LogValue.token('runtime_settings'),
        'phase': LogValue.token('queued'),
        'operationId': LogValue.count(operation),
      },
    );
    runDetachedAction(
      event: LogEvents.agentRuntimeSettingsPersistFailed,
      within: InteractionBudgets.storage,
      fields: {
        'action': LogValue.token('runtime_settings'),
        'operationId': LogValue.count(operation),
      },
      action: () async {
        try {
          await previous;
          if (!mounted || !identical(owner, _runtimeOwner)) {
            throw const AsyncOperationCancelledException(
              'runtime_settings_owner_retired',
            );
          }
          // Resolve the transformation only after the previous persistence
          // settles, including when its caller-visible deadline has elapsed.
          // A timed-out write may still commit; releasing early loses edits.
          final notifier = ref.read(agentRuntimeSettingsProvider.notifier);
          await notifier.waitForLoad();
          if (!mounted || !identical(owner, _runtimeOwner)) {
            throw const AsyncOperationCancelledException(
              'runtime_settings_owner_retired',
            );
          }
          final next = change(ref.read(agentRuntimeSettingsProvider));
          await notifier.update(next);
          AppLogger.instance.event(
            LogEvents.uiPrivacySettingsObserved,
            fields: {
              'action': LogValue.token('runtime_settings'),
              'phase': LogValue.token('committed'),
              'operationId': LogValue.count(operation),
              'memoryEnabled': LogValue.flag(next.memoryEnabled),
              'userProfileEnabled': LogValue.flag(next.userProfileEnabled),
              'backgroundLearningEnabled': LogValue.flag(
                next.backgroundLearningEnabled,
              ),
              'elapsedMs': LogValue.elapsed(timer.elapsed),
            },
          );
        } catch (error) {
          if (mounted &&
              identical(owner, _runtimeOwner) &&
              error is! AsyncOperationCancelledException) {
            final l10n = AppLocalizations.of(context)!;
            AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
          }
          rethrow;
        } finally {
          done.complete();
        }
      },
    );
  }

  void _updateWebDisplay(Future<void> Function() save) {
    runDetachedAction(
      event: LogEvents.settingsPersistFailed,
      within: InteractionBudgets.storage,
      action: () async {
        try {
          await save();
        } catch (error) {
          if (mounted) {
            final l10n = AppLocalizations.of(context)!;
            AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
          }
          rethrow;
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final runtime = ref.watch(agentRuntimeSettingsProvider);
    final webDisplay = ref.watch(webSearchSettingsProvider);
    final autonomy = ref.watch(
      agentChatSettingsProvider.select((settings) => settings.autonomy),
    );
    final soul = ref.watch(runtimeSoulDocumentProvider);
    final loaded = _runtimeLoaded;

    return ListView(
      shrinkWrap: widget.shrinkWrap,
      padding: EdgeInsets.only(
        bottom: AppSpacing.xl + MediaQuery.of(context).padding.bottom,
      ),
      children: [
        ?widget.header,
        SectionHeader(label: l10n.runtimeSettingsIdentitySection),
        SettingsCard(
          children: [
            SettingsRow(
              key: RuntimeAgentSettingsBody.identityKey,
              icon: AppIcons.fingerprint,
              title: l10n.runtimeSettingsIdentityTitle,
              subtitle: soul.when(
                data: (document) => document.isCustom
                    ? l10n.runtimeSettingsIdentityCustom
                    : l10n.runtimeSettingsIdentityBuiltIn,
                loading: () => l10n.loading,
                error: (error, _) {
                  AppLogger.instance.event(
                    LogEvents.uiSectionUnavailable,
                    fields: {
                      'entityKind': LogValue.token(
                        'runtime_agent_settings_screen',
                      ),
                      'errorRuntimeType': LogValue.errorType(error),
                      'errorCode': LogValue.errorCode(
                        AppErrorCode.asyncReadFailed,
                      ),
                    },
                    error: error,
                  );
                  return l10n.runtimeSettingsIdentityLoadFailed;
                },
              ),
              onTap: () => Navigator.push(
                context,
                platformPageRoute(
                  builder: (_) => const RuntimeSoulEditorScreen(),
                ),
              ),
            ),
          ],
        ),
        SectionHeader(label: l10n.agenticChatsPermissionsTitle),
        SettingsCard(
          children: [
            SettingsRow(
              key: RuntimeAgentSettingsBody.permissionKey,
              icon: agentAutonomyIcon(autonomy),
              title: l10n.runtimeSettingsPermissionSection,
              rightText: agentAutonomyLabel(l10n, autonomy),
              onTap: () => Navigator.push(
                context,
                platformPageRoute(
                  builder: (_) => const RuntimePermissionModeScreen(),
                ),
              ),
            ),
          ],
        ),
        SectionHeader(label: l10n.runtimeSettingsMemorySection),
        SettingsCard(
          children: [
            SettingsToggleRow(
              key: RuntimeAgentSettingsBody.memoryKey,
              icon: AppIcons.memory,
              title: l10n.runtimeSettingsMemoryTitle,
              subtitle: l10n.runtimeSettingsMemorySubtitle,
              value: runtime.memoryEnabled,
              onChanged: loaded
                  ? (value) => _updateRuntime(
                      (current) => current.copyWith(memoryEnabled: value),
                    )
                  : null,
            ),
            SettingsToggleRow(
              key: RuntimeAgentSettingsBody.userProfileKey,
              icon: AppIcons.personOutline,
              title: l10n.agentMemoryProfileTitle,
              subtitle: l10n.runtimeSettingsUserProfileSubtitle,
              value: runtime.userProfileEnabled,
              onChanged: loaded
                  ? (value) => _updateRuntime(
                      (current) => current.copyWith(userProfileEnabled: value),
                    )
                  : null,
            ),
            SettingsToggleRow(
              key: RuntimeAgentSettingsBody.learningKey,
              icon: AppIcons.lightbulb,
              title: l10n.runtimeSettingsLearningTitle,
              subtitle: l10n.runtimeSettingsLearningSubtitle,
              value: runtime.backgroundLearningEnabled,
              onChanged: loaded
                  ? (value) => _updateRuntime(
                      (current) =>
                          current.copyWith(backgroundLearningEnabled: value),
                    )
                  : null,
            ),
            RuntimeSettingsCardNote(l10n.runtimeSettingsMemoryFootnote),
          ],
        ),
        SectionHeader(label: l10n.webSearch),
        SettingsCard(
          children: [
            SettingsToggleRow(
              key: RuntimeAgentSettingsBody.sourcesKey,
              icon: AppIcons.link,
              title: l10n.agentSettingsShowSourcesSection,
              subtitle: l10n.showSourcesDescription,
              value: webDisplay.showCitations,
              onChanged: (value) => _updateWebDisplay(
                () => ref
                    .read(webSearchSettingsProvider.notifier)
                    .updateShowCitations(value),
              ),
            ),
            SettingsToggleRow(
              key: RuntimeAgentSettingsBody.searchImagesKey,
              icon: AppIcons.image,
              title: l10n.agentSettingsShowSearchImages,
              value: webDisplay.showSearchImages,
              onChanged: (value) => _updateWebDisplay(
                () => ref
                    .read(webSearchSettingsProvider.notifier)
                    .updateShowSearchImages(value),
              ),
            ),
          ],
        ),
        SectionHeader(label: l10n.agentBrowserSitesTitle),
        RuntimeSignedInSitesCard(description: l10n.runtimeSettingsSitesBody),
      ],
    );
  }
}

/// The default permission mode for new chats, as the three mode cards.
class RuntimePermissionModeScreen extends ConsumerWidget {
  /// Creates the screen.
  const RuntimePermissionModeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final autonomy = ref.watch(
      agentChatSettingsProvider.select((settings) => settings.autonomy),
    );
    final resolved = ref.watch(isAgentChatSettingsResolvedProvider);
    return SettingsScaffold(
      title: l10n.runtimeSettingsPermissionSection,
      child: ListView(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.l,
          AppSpacing.l,
          AppSpacing.xl + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          AppCallout(
            tone: CalloutTone.info,
            icon: AppIcons.infoOutline,
            message: l10n.runtimeSettingsPermissionBody,
          ),
          const SizedBox(height: AppSpacing.l),
          if (resolved)
            AgentAutonomySelector(
              value: autonomy,
              defaultMode: autonomy,
              onChanged: (mode) {
                if (mode == null) return;
                runDetachedAction(
                  event: LogEvents.settingsAgentChatPersistFailed,
                  within: InteractionBudgets.storage,
                  action: () async {
                    try {
                      await ref
                          .read(agentChatSettingsProvider.notifier)
                          .updateAutonomy(mode);
                    } catch (error) {
                      if (context.mounted) {
                        AppFeedback.error(
                          context,
                          l10n.failedToSave(l10n.unknownError),
                        );
                      }
                      rethrow;
                    }
                  },
                );
              },
            )
          else
            Padding(
              padding: const EdgeInsets.all(AppSpacing.xl),
              child: Center(
                child: CircularProgressIndicator(color: context.chroma.accent),
              ),
            ),
        ],
      ),
    );
  }
}
