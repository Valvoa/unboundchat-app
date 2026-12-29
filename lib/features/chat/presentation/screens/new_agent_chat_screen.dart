// SPDX-License-Identifier: MIT
import '../../../../shared/providers/connectivity_provider.dart';
import '../widgets/agent_model_access_notice.dart';
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import '../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../e2e/presentation/hermes_transport_indicator.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/providers/draft_provider.dart';
import '../../domain/conversation_list_item.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../../hermes/hermes_send_provider.dart';
import '../../../hermes/hermes_conversation_repository.dart';
import '../../../hermes/hermes_media.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import '../../domain/engine_ref.dart';
import '../providers/chat_engine_ports.dart';
import '../providers/conversation_port_bindings.dart';
import '../widgets/chat_app_bar.dart';
import '../widgets/hermes_chat_header.dart';
import '../widgets/hermes_chat_input.dart';

// Catalog emissions recreate every agent. Compare the selected agent's visible
// fields so another gateway's status cannot reconstruct this unsaved composer.
typedef _ComposerCatalog = ({
  bool isLoading,
  bool ready,
  String? label,
  ConversationListAvailability? availability,
  bool canCreateDraft,
});

_ComposerCatalog _composerCatalog(
  AsyncValue<ChatEngineCatalog> value,
  HermesEngine engine,
) {
  final catalog = value.asData?.value;
  final agent = catalog?.agents
      .where((agent) => agent.engine == engine)
      .firstOrNull;
  return (
    isLoading: value.isLoading,
    ready: catalog?.state == ChatEngineCatalogState.ready,
    label: agent?.label,
    availability: agent?.availability,
    canCreateDraft: agent?.canCreateDraft == true,
  );
}

/// An unsaved composer. No binding or empty conversation exists before Send.
class NewAgentChatScreen extends ConsumerWidget {
  const NewAgentChatScreen({
    super.key,
    required this.engine,
    this.desktopEmbedded = false,
  });
  final HermesEngine engine;
  final bool desktopEmbedded;

  @override
  Widget build(BuildContext context, WidgetRef ref) => _NewAgentChatComposer(
    key: ValueKey((
      ref.watch(localDataIdentityProvider),
      ref.watch(localDataPartitionAccessProvider),
      ref.watch(localDataWorkAdmissionBarrierProvider).graphGeneration,
    )),
    engine: engine,
    desktopEmbedded: desktopEmbedded,
  );
}

class _NewAgentChatComposer extends ConsumerStatefulWidget {
  const _NewAgentChatComposer({
    super.key,
    required this.engine,
    this.desktopEmbedded = false,
  });
  final HermesEngine engine;
  final bool desktopEmbedded;

  @override
  ConsumerState<_NewAgentChatComposer> createState() =>
      _NewAgentChatScreenState();
}

/// A model and an agent new chat share the plain new-chat draft slot, so the
/// text moves with a target switch made while no send of it is in flight.
final String? _newChatSlot = newChatDraftKey(null);

class _NewAgentChatScreenState extends ConsumerState<_NewAgentChatComposer> {
  Future<int>? _creation;
  int? _createdId;
  bool Function()? _savedOwner;

  /// Whether this screen carries the shared new-chat text. One opened while a
  /// send of that text is in flight leaves the slot to its sender.
  late final bool _carries;

  /// The field's text as this screen gave it to the slot: the carried text,
  /// then each edit. A first send takes the slot only while it holds this, so
  /// a voice note or a caption-less file never takes a text it never showed.
  String _fieldText = '';

  /// The newest edit made during this screen's own first send. It reaches the
  /// slot only if that send fails.
  String? _heldEdit;

  void _keepEdit(String text) {
    // After a media first send the chat exists: the text is no new-chat draft.
    if (!_carries || !mounted || _createdId != null) return;
    if (_creation != null) {
      _heldEdit = text;
      return;
    }
    _fieldText = text;
    ref.read(draftProvider.notifier).updateDraft(_newChatSlot, text);
  }

  @override
  void initState() {
    super.initState();
    final watch = Stopwatch()..start();
    final drafts = ref.read(draftProvider.notifier);
    _carries = !drafts.isSending(_newChatSlot);
    if (_carries) _fieldText = drafts.getDraft(_newChatSlot);
    AppLogger.instance.event(
      LogEvents.chatAgentComposerStarted,
      fields: {
        'gatewayId': LogValue.ref(LogRef.gateway(widget.engine.gatewayId)),
        'draftCarried': LogValue.flag(_fieldText.isNotEmpty),
      },
    );
    ref.listenManual(chatEngineCatalogProvider, (_, next) {
      final error = next.error;
      if (error != null) {
        AppLogger.instance.event(
          LogEvents.chatAgentComposerFailed,
          fields: {
            'gatewayId': LogValue.ref(LogRef.gateway(widget.engine.gatewayId)),
            ...asyncReadFailureFields(error),
          },
          error: error,
        );
      } else if (next.asData?.value case final catalog?) {
        final agent = catalog.agents
            .where((a) => a.engine == widget.engine)
            .firstOrNull;
        AppLogger.instance.event(
          agent?.canCreateDraft != true ||
                  catalog.state != ChatEngineCatalogState.ready
              ? LogEvents.chatAgentComposerDegraded
              : LogEvents.chatAgentComposerObserved,
          fields: {
            'gatewayId': LogValue.ref(LogRef.gateway(widget.engine.gatewayId)),
            'state': LogValue.token(catalog.state.name),
            'availability': LogValue.token(
              agent?.availability.name ?? 'missing',
            ),
            'enabled': LogValue.flag(agent?.canCreateDraft == true),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
            if (agent?.canCreateDraft != true ||
                catalog.state != ChatEngineCatalogState.ready) ...{
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentSelectionUnavailable,
              ),
              'errorRuntimeType': LogValue.errorType(StateError('admission')),
            },
          },
        );
      }
    }, fireImmediately: true);
  }

  Future<void> _send(String text) => _save(text);

  Future<void> _sendMedia(HermesStoredMedia asset, String caption) =>
      _save(caption, asset: asset, deferNavigation: true);

  Future<void> _save(
    String text, {
    HermesStoredMedia? asset,
    bool deferNavigation = false,
  }) async {
    if (_creation != null) _rejectSend('creation_in_progress');
    final identity = ref.read(localDataIdentityProvider);
    final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
    final generation = barrier.graphGeneration;
    final inputAllowed = LockOverlay.captureInputAdmission(context);
    final route = ModalRoute.of(context);
    bool owner() =>
        mounted &&
        barrier.isCurrentGeneration(identity, generation) &&
        ref.read(localDataIdentityProvider) == identity &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready;
    bool current() => owner() && inputAllowed() && (route?.isCurrent ?? true);
    if (!current()) _rejectSend('composer_owner_changed');
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.chatAgentCreationStarted,
      fields: {
        'gatewayId': LogValue.ref(LogRef.gateway(widget.engine.gatewayId)),
        'mediaCount': LogValue.count(asset == null ? 0 : 1),
        'conversationExists': LogValue.flag(_createdId != null),
      },
    );
    // Calling through Future.sync also catches a synchronous admission error.
    final work = Future<int>.sync(
      () => asset != null || _createdId != null
          ? ref.read(hermesDraftMessageSenderProvider)(
              ProviderScope.containerOf(context, listen: false),
              widget.engine.gatewayId,
              _createdId,
              asset,
              text,
              current,
            )
          : ref.read(agentConversationStarterProvider)(widget.engine, text),
    );
    setState(() {
      _creation = work;
    });
    // A first send takes its text out of the shared slot, so no composer shows
    // it or sends it again. A failed one puts the newest text back.
    final drafts = ref.read(draftProvider.notifier);
    final ownSlot = _carries && _createdId == null;
    final slot = ownSlot ? drafts.captureSubmittedDraft(_newChatSlot) : null;
    final taken = ownSlot && drafts.getDraft(_newChatSlot) == _fieldText
        ? _fieldText
        : '';
    final settled = taken.isEmpty ? null : drafts.markSending(_newChatSlot);
    _heldEdit = null;
    if (taken.isNotEmpty) {
      runDetachedAction(
        event: LogEvents.settingsPersistFailed,
        within: InteractionBudgets.storage,
        fields: {'phase': LogValue.token('chat_draft_clear')},
        action: slot!.clear,
      );
    }
    // HermesChatInput bounds the visible wait while retaining actual settlement.
    // Returning early here would falsely acknowledge and clear an unsaved draft.
    try {
      final id = await work;
      AppLogger.instance.event(
        LogEvents.chatAgentCreationOk,
        fields: {
          'gatewayId': LogValue.ref(LogRef.gateway(widget.engine.gatewayId)),
          'conversationId': LogValue.ref(LogRef.rowId(id)),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (!mounted || !owner()) return;
      _createdId = id;
      _savedOwner = owner;
      if (deferNavigation) {
        setState(() => _creation = null);
        return;
      }
      if (current()) {
        context.goRoute(ChatRoute(id));
      } else {
        // A sheet or lock can hide this route at settlement. Wait for a real
        // visible frame rather than accepting another message into this draft.
        WidgetsBinding.instance.addPostFrameCallback(_openSavedWhenVisible);
      }
    } catch (error) {
      AppLogger.instance.event(
        asyncFailureIsTimeout(error)
            ? LogEvents.chatAgentCreationTimedOut
            : LogEvents.chatAgentCreationFailed,
        fields: {
          'gatewayId': LogValue.ref(LogRef.gateway(widget.engine.gatewayId)),
          'errorRuntimeType': LogValue.errorType(error),
          'reason': LogValue.token(hermesCreationFailureReason(error)),
          'errorCode': LogValue.errorCode(AppErrorCode.agentChatCreationFailed),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: error,
      );
      final back = _heldEdit ?? taken;
      if (slot != null &&
          slot.isCurrent() &&
          back.isNotEmpty &&
          drafts.getDraft(_newChatSlot).isEmpty) {
        _fieldText = back;
        drafts.updateDraft(_newChatSlot, back);
      }
      if (mounted) setState(() => _creation = null);
      rethrow;
    } finally {
      settled?.call();
      _heldEdit = null;
    }
  }

  Never _rejectSend(String reason) {
    final error = StateError(reason);
    AppLogger.instance.event(
      LogEvents.chatAgentCreationFailed,
      fields: {
        'reason': LogValue.token(reason),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.agentChatCreationFailed),
      },
    );
    throw error;
  }

  void _openSavedWhenVisible(Duration elapsed) {
    if (!mounted || _createdId == null || _savedOwner?.call() != true) return;
    final foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (foreground &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        LockOverlay.captureInputAdmission(context)() &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready) {
      context.goRoute(ChatRoute(_createdId!));
      return;
    }
    // Observe frames without requesting any: no timer, idle loop or animation.
    WidgetsBinding.instance.addPostFrameCallback(_openSavedWhenVisible);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final identity = ref.watch(localDataIdentityProvider);
    final access = ref.watch(localDataPartitionAccessProvider);
    final live = ref.watch(
      chatEngineCatalogProvider.select(
        (value) => _composerCatalog(value, widget.engine),
      ),
    );
    // Once live data is ready, the initial deadline's loading transitions no
    // longer affect presentation and must not invalidate the selected view.
    final catalog = live.isLoading
        ? ref.watch(
            boundedChatEngineCatalogProvider.select(
              (value) => _composerCatalog(value, widget.engine),
            ),
          )
        : live;
    final canCompose =
        access == LocalDataPartitionAccess.ready &&
        catalog.ready &&
        catalog.canCreateDraft;
    final body = AgentIdentityHost(
      gatewayId: widget.engine.gatewayId,
      child: Column(
        children: [
          HermesChatHeader(
            networkOffline:
                ref.watch(networkStatusProvider) == NetworkStatus.offline,
            modeLabel:
                ref
                        .watch(
                          hermesHeaderModeProvider(widget.engine.gatewayId),
                        )
                        .mode ==
                    'simple'
                ? l10n.hermesSimpleModeSheetTitle
                : null,
            onOpenAgent: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => HermesManagementScreen(
                  initialGatewayId: widget.engine.gatewayId,
                ),
              ),
            ),
            privacyIndicator: HermesTransportIndicator(
              gatewayId: widget.engine.gatewayId,
            ),
            title: catalog.label ?? l10n.hermes,
            engineLabel: catalog.label,
            connected: switch (catalog.availability) {
              ConversationListAvailability.available => true,
              ConversationListAvailability.unavailable ||
              ConversationListAvailability.missing => false,
              _ => null,
            },
            availabilityLabel: switch (catalog.availability) {
              ConversationListAvailability.available =>
                l10n.enginePickerAvailable,
              ConversationListAvailability.unavailable => l10n.syncOffline,
              _ =>
                catalog.isLoading ? l10n.loading : l10n.enginePickerUnavailable,
            },
            onBack: widget.desktopEmbedded
                ? null
                : () => Navigator.maybePop(context),
            onEnginePicker: _creation == null
                ? () => openChatEnginePicker(
                    context,
                    ref,
                    draftAgentEngine: widget.engine,
                  )
                : null,
          ),
          AgentModelAccessNotice(gatewayId: widget.engine.gatewayId),
          const Expanded(child: SizedBox.expand()),
          SafeArea(
            top: false,
            child: HermesChatInput(
              key: ValueKey(identity),
              accountIdentity: identity,
              sendScope: this,
              onSend: _send,
              mediaPicker: ref.watch(hermesMediaPickerProvider),
              voiceRecorder: ref.watch(hermesVoiceRecorderProvider),
              onSendMedia: _sendMedia,
              onMediaBatchSettled: () {
                if (_createdId != null) _openSavedWhenVisible(Duration.zero);
              },
              isRouteCurrent: () => ModalRoute.of(context)?.isCurrent ?? true,
              // Read, not watched: the composer applies it only when created
              // (a layout flip or an account switch remounts it).
              initialText: _carries
                  ? ref.read(draftProvider.notifier).getDraft(_newChatSlot)
                  : null,
              onTextChanged: _keepEdit,
              enabled: canCompose,
              disabledMessage: canCompose
                  ? null
                  : _creation != null
                  ? l10n.conversationListNotConfirmed
                  : catalog.isLoading
                  ? l10n.loading
                  : l10n.enginePickerUnavailable,
            ),
          ),
        ],
      ),
    );
    return widget.desktopEmbedded
        ? body
        : Scaffold(
            backgroundColor: context.chroma.canvas,
            body: SafeArea(child: body),
          );
  }
}
