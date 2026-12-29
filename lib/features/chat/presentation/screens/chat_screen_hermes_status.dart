// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

class _HermesTransientStatusNotice extends StatelessWidget {
  const _HermesTransientStatusNotice({
    required this.status,
    required this.onStop,
    required this.stopPending,
    required this.stopState,
  });

  final HermesTransientStatus status;
  final VoidCallback? onStop;
  final bool stopPending;
  final HermesLiveStopState? stopState;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final label = switch (status.kind) {
      HermesTransientStatusKind.typing => l10n.agentTypingStatus(
        AgentIdentityScope.nameOf(context),
      ),
      HermesTransientStatusKind.working => l10n.agentWorkingStatus(
        AgentIdentityScope.nameOf(context),
      ),
    };
    final stopLabel = switch (stopState) {
      HermesLiveStopState.requested => l10n.hermesStopRequested,
      HermesLiveStopState.unknown => l10n.hermesStopNotConfirmed,
      HermesLiveStopState.disconnected ||
      HermesLiveStopState.unavailable => l10n.hermesPromptRequestUnavailable,
      null => null,
    };
    return HermesTypingIndicator(
      key: const ValueKey('hermes-transient-status'),
      label: label,
      detail: stopLabel,
      working: status.kind == HermesTransientStatusKind.working,
      onStop: onStop,
      stopPending: stopPending,
    );
  }
}

/// Lets the live notice leave the way it arrived instead of vanishing.
///
/// Only the exit animates here. The notice runs its own entrance, so the
/// incoming side switches in at once. Every status shares the notice's
/// key, so typing → working updates in place rather than cross-fading two
/// statuses (the Hermes scope tests treat a superseded status still on screen
/// as a fencing bug). The caller keys this by its interaction scope: a scope
/// change replaces the whole switcher, so a fenced status is gone in the same
/// frame instead of fading out. The leaving copy is inert — no Stop, no
/// focus, no live-region announcement — while it fades.
class _HermesTransientStatusExit extends StatelessWidget {
  const _HermesTransientStatusExit({required this.notice, super.key});

  final Widget? notice;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      // Instant in (the notice has its own entrance), timed out. An instant
      // forward also completes at once, so an exit that begins right after an
      // arrival still takes the exit curve instead of inheriting the entry's.
      duration: AppMotion.instant,
      reverseDuration: AppMotion.accessible(context, AppMotion.med),
      switchOutCurve: AppMotion.easeOut,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: SizeTransition(
          sizeFactor: animation,
          // Settle toward the composer the notice sits on.
          alignment: AlignmentDirectional.bottomStart,
          child: child,
        ),
      ),
      layoutBuilder: (current, previous) => Stack(
        alignment: AlignmentDirectional.bottomStart,
        children: [
          for (final child in previous) _inert(child, leaving: true),
          if (current != null) _inert(current, leaving: false),
        ],
      ),
      child: notice,
    );
  }

  /// Same wrapper on both sides, keyed like the entry it wraps, so an entry
  /// that starts leaving keeps its element (and its running loop) and only
  /// the flags flip.
  static Widget _inert(Widget child, {required bool leaving}) => IgnorePointer(
    key: child.key,
    ignoring: leaving,
    child: ExcludeFocus(
      excluding: leaving,
      child: ExcludeSemantics(excluding: leaving, child: child),
    ),
  );
}

String? _hermesAvailabilityMessage(
  AppLocalizations l10n,
  HermesConversationAvailability availability,
  String? importedFrom,
  String agentName,
) => importedFrom != null
    ? l10n.hermesImportedReadOnly(
        HermesSourcePlatform.label(l10n, importedFrom),
      )
    : switch (availability) {
        HermesConversationAvailability.archived => l10n.hermesArchivedMessage,
        HermesConversationAvailability.missing ||
        HermesConversationAvailability.unavailable =>
          l10n.agentUnavailableMessage(agentName),
        HermesConversationAvailability.unknown ||
        HermesConversationAvailability.available => null,
      };

/// True when the delivery read failed because the chat's relay link is gone.
bool _isHermesRelayLinkGone(Object? deliveryError) =>
    deliveryError is HermesMessengerException &&
    deliveryError.reason == HermesMessengerFailure.channelNotFound;

/// Archived-chat actions share the chat's existing route and account guards.
extension _HermesArchivedChatActions on _HermesChatScreenState {
  /// The stream error Retry can help with. A lost relay link is not one:
  /// Retry would only repeat the same failing read.
  Object? get _retryableStreamError =>
      _richStreamError ??
      (_isHermesRelayLinkGone(_deliveryStreamError)
          ? null
          : _deliveryStreamError);

  (bool, bool) _watchArchiveState() {
    final provider = hermesChatLocallyArchivedProvider(widget.conversationId);
    final localArchive = ref.watch(provider);
    ref.listen(provider, (previous, next) {
      final error = next.error;
      if (error == null) return;
      reportHermesArchiveReadFailure(widget.conversationId, error);
    });
    return (
      (localArchive.asData?.value ?? false) ||
          _delivery.availability == HermesConversationAvailability.archived,
      // A chat whose relay link is gone reads like a removed chat.
      localArchive.hasError || _isHermesRelayLinkGone(_deliveryStreamError),
    );
  }

  Future<void> _restoreArchivedChat() async {
    if (_restorePending) return;
    final owner = _hermesScope;
    final uiOwner = _interactionScope;
    _setRestorePending(true);
    try {
      await runHermesChatAction<void>(
        conversationId: widget.conversationId,
        operation: 'restore_chat',
        action: () async {
          final archiveProvider = hermesChatLocallyArchivedProvider(
            widget.conversationId,
          );
          final bool locallyArchived =
              ref.read(archiveProvider).asData?.value ??
              await bounded<bool>(
                ref.read(archiveProvider.future),
                within: InteractionBudgets.storage,
                onTimeout: LogEvents.uiHermesChatActionTimedOut,
                fields: {
                  'operation': LogValue.token('restore_archive_state'),
                  'conversationId': LogValue.count(widget.conversationId),
                },
              );
          if (!_isCurrentScope(uiOwner, owner)) {
            throw StateError('conversation_owner_changed');
          }
          if (_delivery.availability ==
              HermesConversationAvailability.archived) {
            final restore = ref.read(hermesChatRestoreProvider);
            await runHermesChatAction<void>(
              conversationId: widget.conversationId,
              operation: 'restore_channel',
              action: () async {
                final binding = await bounded(
                  owner.messengerRepository.loadConversationBinding(
                    widget.conversationId,
                  ),
                  within: InteractionBudgets.storage,
                  onTimeout: LogEvents.uiHermesChatActionTimedOut,
                  fields: {
                    'operation': LogValue.token('restore_binding'),
                    'conversationId': LogValue.count(widget.conversationId),
                  },
                );
                if (!_isCurrentScope(uiOwner, owner)) {
                  throw StateError('conversation_owner_changed');
                }
                await restore(binding.gatewayId, binding.channelId);
              },
            );
          }
          if (!_isCurrentScope(uiOwner, owner)) {
            throw StateError('conversation_owner_changed');
          }
          if (locallyArchived) {
            final port = ref.read(conversationListPortProvider);
            await runHermesChatAction<void>(
              conversationId: widget.conversationId,
              operation: 'restore_local_chat',
              action: () async {
                if (port == null) {
                  throw StateError('conversation_unarchive_unavailable');
                }
                final result = await bounded<ConversationMutationOutcome>(
                  port.setArchived(widget.conversationId, false),
                  within: InteractionBudgets.storage,
                  onTimeout: LogEvents.uiHermesChatActionTimedOut,
                  fields: {
                    'operation': LogValue.token('restore_local_chat'),
                    'conversationId': LogValue.count(widget.conversationId),
                  },
                );
                if (result != ConversationMutationOutcome.confirmed) {
                  throw result == ConversationMutationOutcome.rejected
                      ? const HermesChatActionException.rejected()
                      : const HermesChatActionException.unknown();
                }
              },
            );
          }
        },
      );
    } on Object catch (error) {
      // runHermesChatAction records the typed error and stable code above.
      if (_isCurrentScope(uiOwner, owner) && mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.error(
          context,
          isHermesChatActionUnknown(error)
              ? l10n.hermesActionUncertain
              : l10n.agentProblemUnavailable(
                  ref
                          .read(
                            hermesConversationEngineLabelProvider(
                              widget.conversationId,
                            ),
                          )
                          .value ??
                      l10n.hermesAgents,
                ),
        );
      }
    } finally {
      if (mounted) _setRestorePending(false);
    }
  }

  bool get _isAppInteractionVisible {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  bool _isCurrentScope(Object uiOwner, HermesChatScope owner) =>
      _ownsStateLifetime(uiOwner, owner) &&
      _isAppInteractionVisible &&
      ModalRoute.of(context)?.isCurrent == true;

  bool _ownsStateLifetime(Object uiOwner, HermesChatScope owner) =>
      mounted &&
      identical(uiOwner, _interactionScope) &&
      owner.identity == _hermesScope.identity &&
      identical(owner.messengerRepository, _hermesScope.messengerRepository) &&
      identical(owner.richRepository, _hermesScope.richRepository) &&
      identical(
        owner.transientStatusStore,
        _hermesScope.transientStatusStore,
      ) &&
      identical(
        owner.statusLeaseCoordinator,
        _hermesScope.statusLeaseCoordinator,
      );
}
