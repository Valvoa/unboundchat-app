import '../../../agent/data/providers/agent_engagement_provider.dart';
import '../../domain/conversation_commands.dart';
import '../../domain/conversation_read_boundary.dart';
import '../../../hermes/agent_display_name_provider.dart';
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import '../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../e2e/presentation/hermes_transport_indicator.dart';
import '../hermes_send.dart';
import '../../../settings/presentation/widgets/privacy/ai_transfer_review.dart';
import '../../../hermes/hermes_media_android_export_port.dart';
// ignore_for_file: use_build_context_synchronously

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../agent/data/providers/agent_runtime_provider.dart';
import '../../../../services/free_tier/free_tier_providers.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/storage/secure_storage_service.dart'
    show ApiProvider;
import '../../../settings/presentation/screens/api_key_setup_screen.dart';
import '../../../settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/navigation/chat_transition_diagnostics.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' as tables;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/utils/log_ref.dart';
import '../../data/providers/chat_service_providers.dart';
import '../../data/repositories/attachment_repository.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/ambient_motion.dart';
import '../../../../services/chat/chat_streaming_service.dart';
import '../../../../services/file/file_picker_service.dart'
    show
        AttachmentType,
        FilePickerService,
        PickedAttachment,
        filePickerServiceProvider;
import '../../../../services/subscription/subscription_providers.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/presentation/providers/system_prompt_provider.dart';
import '../../../agent/presentation/widgets/agent_run_history_sheet.dart';
import '../../../agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart';
import '../../../agent/data/providers/agent_run_state_provider.dart';
import '../../../agent/data/repositories/agent_run_repository.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../../e2e/data/history_import_provider.dart';
import '../../../hermes/presentation/widgets/hermes_source_platform.dart';
import '../../../hermes/hermes_interactive_messenger.dart';
import '../../../hermes/hermes_interactive_messenger_provider.dart';
import '../../../hermes/hermes_chat_lifecycle.dart';
import '../../../hermes/hermes_rich_message.dart';
import '../../../hermes/hermes_media.dart';
import '../../../hermes/hermes_transient_status.dart';
import '../../domain/conversation_unread.dart';
import '../../domain/hermes_cron_delivery.dart';
import '../../domain/hermes_home_notice.dart';
import '../../domain/hermes_message_buttons.dart';
import '../../domain/repositories/message_repository.dart';
import '../controllers/chat_scroll_controller.dart';
import '../controllers/chat_sender.dart';
import '../controllers/hermes_chat_scope.dart';
import '../controllers/hermes_delivery_selection.dart';
import '../controllers/hermes_send_lifetime.dart';
import '../controllers/send_acknowledgement.dart';
import '../helpers/chat_attachment_handlers.dart';
import '../providers/chat_providers.dart';
import '../providers/chat_projection_cache_provider.dart';
import '../providers/conversation_list_ports.dart';
import '../../data/providers/conversation_list_provider.dart'
    show hermesConversationEngineLabelProvider;
import '../../domain/engine_ref.dart';
import 'new_agent_chat_screen.dart';
import '../widgets/agent_model_access_notice.dart';
import '../providers/chat_streaming_controller.dart';
import '../widgets/chat_app_bar.dart';
import '../widgets/chat_key_setup_strip.dart';
import '../widgets/chat_composer_overlay.dart';
import '../widgets/chat_empty_state.dart';
import '../widgets/chat_input.dart';
import '../widgets/missing_attachment_recovery_dialog.dart';
import '../controllers/missing_attachment_recovery.dart';
import '../widgets/chat_message_list.dart';
import '../widgets/chat_reading_column.dart';
import '../widgets/jump_to_latest_button.dart';
import '../widgets/hermes_catch_up_indicator.dart';
import '../widgets/hermes_chat_header.dart';
import '../../../hermes/hermes_native_control.dart';
import '../native_controls/hermes_native_controls_controller.dart';
import '../native_controls/hermes_native_control_dialog.dart';
import '../native_controls/hermes_native_control_labels.dart';
import '../widgets/hermes_chat_input.dart';
import '../widgets/hermes_media_bubble.dart';
import '../widgets/hermes_missed_messages_divider.dart';
import '../widgets/hermes_prompt_card.dart';
import '../widgets/hermes_thread_parent_link.dart';
import '../widgets/hermes_typing_indicator.dart';
import '../../../../shared/providers/connectivity_provider.dart';
import '../widgets/conversation_search_bar.dart';
import '../widgets/search_occurrence.dart';
import '../widgets/search_display_text.dart';
import '../helpers/search_message_text.dart';
import '../widgets/empty_state_pillrow.dart';
import '../widgets/system_prompt_selector.dart';
import 'image_gallery_screen.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/sync_locked_banner.dart';
import '../../../../shared/widgets/lock_overlay.dart';

part 'chat_screen_hermes_buttons.dart';
part 'chat_screen_hermes_native_controls.dart';
part 'chat_screen_hermes_send.dart';
part 'chat_screen_hermes_subscriptions.dart';
part 'chat_screen_hermes_status.dart';
part 'chat_screen_unread_visit.dart';
part 'chat_screen_message_navigation.dart';
part 'chat_screen_search.dart';
part 'chat_screen_surfaces.dart';
part 'chat_screen_routes.dart';
part 'chat_screen_ui_lifetime.dart';
part 'chat_screen_projections.dart';

class _ChatScreenState extends ConsumerState<_LocalChatScreen> {
  late final ChatScrollController _scroll;
  double _composerHeight = 0;

  late final FilePickerService _filePickerService;
  late final ChatAttachmentHandlers _attachmentHandlers;
  final Object _attachmentOwner = Object();
  // Extension-method tear-offs allocate a new closure on every access. Keep
  // this row input stable so a saved edit cannot invalidate the whole page.
  late final ValueChanged<Attachment> _onTapImage = _openImageViewer;
  final List<ProviderSubscription<dynamic>> _uiSubscriptions = [];
  int _uiGeneration = 0;
  int _modelChoiceRevision = 0;
  int _promptChoiceRevision = 0;
  ModalRoute<dynamic>? _uiRoute;
  bool _uiRouteCurrent = true;
  late final ChatSender _chatSender;
  // Cached eagerly in initState — Riverpod forbids ref.read() after
  // the State has been unmounted, and dispose() needs to clear the
  // current-conversation tracking.
  late AppLifecycleService _lifecycle;
  late final ProviderContainer _container;
  int? _conversationId;
  bool _readAdmitted = false;
  int? _pendingProjectId;

  /// Side-effect-only subscription to a session's status stream. The
  /// projection into UI-shaped state lives on
  /// [chatStreamingControllerProvider] (which owns its own
  /// subscriptions); this subscription remains here so chat_screen can
  /// react to terminal events (audio cue, scroll-to-response-start,
  /// reasoning-duration cache, failure snackbar) at the exact moment
  /// the service publishes them.
  StreamSubscription<StreamingStatus>? _statusSubscription;
  bool _freeTierExhaustionDialogShown = false;
  bool _freeTierExhaustionCheckInProgress = false;
  bool _historyMutationInProgress = false;

  // Search state (for in-conversation search via Ctrl+F)
  final _searchText = SearchMessageTextCache();
  bool _isSearching = false;
  bool _searchTranscriptExpanded = false;

  // Search highlight text (from navigation)
  String? _highlightQuery;
  SearchNavigationTarget? _searchNavigationTarget;

  // Drag-drop state (desktop only)
  bool _isDragOver = false;

  // Cached messages list for scroll-to-message (set during build).
  // Owned here because both build code and the scroll controller's
  // async callbacks need to read the latest list.
  List<Message>? _currentMessages;
  bool _targetLoadInProgress = false;
  int _unreadPages = 0;
  late final DateTime? _openingUnreadSince;
  bool _openingPositionResolved = false;

  @override
  void initState() {
    super.initState();
    _searchNavigationTarget =
        widget.searchNavigationTarget ??
        (widget.scrollToMessageId != null && widget.conversationId != null
            ? SearchNavigationTarget(
                conversationId: widget.conversationId!,
                messageId: widget.scrollToMessageId,
                query: widget.highlightSearchQuery ?? '',
              )
            : null);
    // As in Hermes, no saved read mark means the boundary is unknown. Do not
    // send the reader to the beginning of an imported transcript.
    _openingUnreadSince = widget.conversationId == null
        ? null
        : ref
              .read(liveConversationProvider(widget.conversationId!))
              .asData
              ?.value
              ?.lastReadAt;
    _openingPositionResolved =
        _searchNavigationTarget?.messageId != null ||
        _openingUnreadSince == null;
    _lifecycle = ref.read(appLifecycleServiceProvider);
    _filePickerService = ref.read(filePickerServiceProvider);
    _initializeUiOwnership();
    _attachmentHandlers = ChatAttachmentHandlers(
      ref: ref,
      readFilePicker: () => ref.read(filePickerServiceProvider),
      attachmentOwner: _attachmentOwner,
      captureAdmission: _captureUiAdmission,
    );
    _scroll = ChatScrollController(
      scrollTargetMessageId:
          _searchNavigationTarget?.messageId ?? widget.scrollToMessageId,
      onScrolledToTarget: () {
        if (mounted) setState(() {});
      },
      reduceMotion: () => mounted && AppMotion.reduce(context),
    );
    _conversationId = widget.conversationId;
    _pendingProjectId = widget.initialProjectId;
    // Capture the ProviderContainer once. Long-running sends (deep
    // research, transcription) outlive the widget — after the first
    // await we cannot trust `ref` to survive widget unmount, but the
    // container does.
    _container = ProviderScope.containerOf(context, listen: false);
    _chatSender = ChatSender(
      ref: ref,
      container: _container,
      scroll: _scroll,
      lifecycle: _lifecycle,
      filePicker: _filePickerService,
      getConversationId: () => _conversationId,
      getInitialProjectId: () => _pendingProjectId,
      setConversationId: (id) => setState(() {
        _conversationId = id;
        _readAdmitted = true;
        _pendingProjectId = null;
      }),
      notifyConversationCreated: (id) => widget.onConversationCreated?.call(id),
      attachStreamingObservers: _attachStreamingObservers,
      isMounted: () => mounted,
      showSnackBar: _showChatSenderSnackBar,
      onHistoryAttachmentFailure: (error, resend) {
        unawaited(
          recoverMissingAttachment(
            context: context,
            ref: ref,
            filePicker: _filePickerService,
            error: error,
            resend: resend,
          ),
        );
      },
      prepareHermesSends: (conversationId, current) => admitHermesSend(
        context,
        _container,
        conversationId,
        callerIsCurrent: current,
      ),
      reviewTransfers: (requests, current) => reviewAiTransfers(
        context,
        _container,
        requests,
        callerIsCurrent: current,
      ),
    );

    // Capture search navigation params
    final targetQuery = _searchNavigationTarget?.query;
    _highlightQuery = targetQuery != null && targetQuery.isNotEmpty
        ? targetQuery
        : widget.highlightSearchQuery;

    _isSearching = _highlightQuery?.isNotEmpty ?? false;
    _searchTranscriptExpanded = _isSearching;
    if (_isSearching) _openingPositionResolved = true;

    // Debug: Log search navigation params
    if (_searchNavigationTarget?.messageId != null) {
      AppLogger.instance.event(
        LogEvents.chatSearchNavigationTrace,
        fields: {
          'messageId': LogValue.ref(
            LogRef.rowId(_searchNavigationTarget?.messageId),
          ),
          'hasHighlightQuery': LogValue.flag(_highlightQuery != null),
        },
      );
    }

    // Track this conversation as currently open (for notification suppression)
    if (_conversationId != null) {
      _lifecycle.setCurrentConversation(_conversationId);
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_conversationId == null) {
        _initializeModelForNewChat();
      } else {
        // Load the conversation's model and check for active streaming
        _initializeModelForExistingChat();
      }
      _attachStreamingObservers();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateUiRoute();
  }

  @override
  void didUpdateWidget(covariant _LocalChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((widget.searchNavigationTarget == null
            ? oldWidget.searchNavigationTarget != null
            : !widget.searchNavigationTarget!.sameNavigationAs(
                oldWidget.searchNavigationTarget,
              )) ||
        oldWidget.scrollToMessageId != widget.scrollToMessageId) {
      _searchNavigationTarget = widget.searchNavigationTarget;
      _highlightQuery =
          _searchNavigationTarget?.query ?? widget.highlightSearchQuery;
      _isSearching = _highlightQuery?.isNotEmpty ?? false;
      _searchTranscriptExpanded |= _isSearching;
      final id = _searchNavigationTarget?.messageId ?? widget.scrollToMessageId;
      if (id != null) {
        _openingPositionResolved = true;
        _scroll.requestMessage(id);
      }
    }
    if (_conversationId == null &&
        widget.initialProjectId != oldWidget.initialProjectId) {
      _pendingProjectId = widget.initialProjectId;
    }
  }

  /// Bind the streaming controller to the current conversation and
  /// (re-)attach the side-effect listener on its status stream. Safe
  /// to call any time the conversation id changes or a new streaming
  /// session has just been registered with the service.
  void _attachStreamingObservers() {
    if (!mounted) return;

    _statusSubscription?.cancel();
    _statusSubscription = null;
    final conversationId = _conversationId;
    final session = conversationId == null
        ? null
        : ref.read(chatStreamingServiceProvider).getSession(conversationId);
    // Controller owns its own subscriptions (content / thinking /
    // status / tool-status) for UI-state projection. chat_screen only
    // observes live-session status for terminal-event side effects below.
    if (_uiRouteCurrent) {
      ref.read(chatStreamingControllerProvider.notifier).bind(_conversationId);
    }
    if (session == null || session.isComplete || session.isCancelled) return;

    _statusSubscription = session.statusStream.listen((status) {
      if (mounted) {
        _handleStreamingStatus(status, session);
      }
    });
  }

  void _handleStreamingStatus(
    StreamingStatus status,
    StreamingSession session,
  ) {
    switch (status) {
      case StreamingStatus.streaming:
        // Controller picks up the streaming state via its own status
        // subscription; nothing to do here.
        break;
      case StreamingStatus.completed:
      case StreamingStatus.cancelled:
        // Play receive sound when streaming completes (not cancelled)
        if (status == StreamingStatus.completed) {
          ref.read(audioCueServiceProvider).playReceive();
        }

        // Capture reasoning duration *before* clearing state. Only on a
        // successful completion — cancelled streams have no persisted
        // assistant message to attach the duration to.
        final reasoningStartedAt = ref
            .read(chatStreamingControllerProvider.notifier)
            .reset(expectedSession: session);
        final shouldPersistDuration =
            status == StreamingStatus.completed && reasoningStartedAt != null;

        _statusSubscription?.cancel();
        _statusSubscription = null;

        if (shouldPersistDuration) {
          _cacheReasoningDuration(
            DateTime.now().difference(reasoningStartedAt),
          );
        }

        // Scroll to show user's question at top after response completes
        Future.delayed(const Duration(milliseconds: 150), () {
          if (mounted) {
            _scroll.scrollToResponseStart(getMessages: () => _currentMessages);
          }
        });

        if (status == StreamingStatus.completed) {
          unawaited(
            _checkFreeTierExhaustion().catchError((
              Object error,
              StackTrace stackTrace,
            ) {
              AppLogger.instance.event(
                LogEvents.chatFreeTierDialogFailed,
                error: error,
                stackTrace: stackTrace,
              );
            }),
          );
        }
        break;
      case StreamingStatus.failed:
        ref
            .read(chatStreamingControllerProvider.notifier)
            .reset(expectedSession: session);
        _statusSubscription?.cancel();
        _statusSubscription = null;
        if (mounted) {
          final session = ref
              .read(chatStreamingServiceProvider)
              .getSession(_conversationId!);
          final l10n = AppLocalizations.of(context)!;
          final failure = session?.failure;
          if (failure?.kind == StreamingFailureKind.historyAttachment &&
              failure!.attachmentReason ==
                  ChatHistoryAttachmentFailure.missing) {
            final metadata = jsonDecode(failure.messageMetadataJson);
            final ids =
                (metadata['streamingFailure']['attachmentIds']
                            as List<dynamic>? ??
                        const <dynamic>[])
                    .whereType<int>()
                    .toList();
            if (ids.isNotEmpty) {
              unawaited(
                recoverMissingAttachment(
                  context: context,
                  ref: ref,
                  filePicker: _filePickerService,
                  error: ChatHistoryAttachmentException(
                    failure.attachmentReason!,
                    failure.fileNames,
                    attachmentIds: ids,
                  ),
                  resend: (excluded) => _chatSender.resendAfterHistoryFailure(
                    l10n,
                    session!.assistantMessageId,
                    excluded,
                  ),
                ),
              );
              return;
            }
          }
          final message = switch (failure?.kind) {
            StreamingFailureKind.historyAttachment =>
              localizeChatHistoryAttachmentFailure(
                l10n,
                session!.model,
                ChatHistoryAttachmentException(
                  failure!.attachmentReason!,
                  failure.fileNames,
                ),
              ),
            StreamingFailureKind.localDataChanged => l10n.failedToSend,
            StreamingFailureKind.privacyAdmission =>
              failure!.admissionFailure ==
                      AiTransferAdmissionFailure.retentionUnavailable
                  ? l10n.zeroRetentionRequestBlocked
                  : l10n.aiSharingReviewFailed,
            null => session?.error ?? l10n.unknownError,
          };
          _showChatSenderSnackBar(
            message: l10n.error(message),
            actionLabel: l10n.retry,
            onAction: () => _sendWithFreeTierAdmission(l10n, () async {
              await _chatSender.retryLast(l10n);
              return true;
            }),
          );
        }
        break;
    }
  }

  Future<bool> _sendWithFreeTierAdmission(
    AppLocalizations l10n,
    Future<bool> Function() send,
  ) async {
    final selected = ref.read(selectedModelKeyProvider);
    if (!ref.read(freeTierSelectedOpenRouterProvider)) return send();
    final identity = ref.read(localDataIdentityProvider);
    final conversationId = _conversationId;
    final blocked = await ref.read(freeTierOffWithAgentProvider.future);
    // Recheck the caller after protected storage, immediately before dispatch.
    if (!mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        _conversationId != conversationId ||
        ref.read(selectedModelKeyProvider) != selected) {
      return false;
    }
    if (!blocked) return send();
    traceFreeTierStatus('send_admission', visible: true, agentAdded: true);
    _showChatSenderSnackBar(message: l10n.freeTierOffWithAgent);
    return false;
  }

  Widget _buildFreeTierBanner(AppLocalizations l10n) {
    if (ref.watch(syncUnlockStateProvider).isUnlockRequired) {
      return SyncLockedBanner(
        onAction: () =>
            unawaited(showSyncUnlockPrompt(context: context, ref: ref)),
      );
    }

    final proAccess = ref.watch(
      entitlementAccessProvider.select((state) => state.pro),
    );
    if (proAccess == EntitlementDecision.granted) {
      final hasApiKeyAsync = ref.watch(hasAnyApiKeyProvider);
      return hasApiKeyAsync.view(
        data: (hasApiKey) => hasApiKey
            ? const SizedBox.shrink()
            : _buildSubscriptionApiKeyBanner(l10n),
        loading: () => const SizedBox.shrink(),
        event: LogEvents.uiSectionUnavailable,
        fields: {'section': LogValue.token('chat_subscription_api_key_banner')},
        invisibleBecause: 'api_key_setup_remains_available_from_settings',
      );
    }

    if (ref.watch(freeTierSelectedOpenRouterProvider) &&
        ref.watch(freeTierOffWithAgentProvider).asData?.value == true) {
      return ChatKeySetupStrip(
        icon: AppIcons.key,
        message: l10n.freeTierOffWithAgent,
        actionLabel: l10n.setUpApiKey,
        onAction: _openApiKeySetup,
      );
    }

    final freeTierAsync = ref.watch(freeTierQuotaPresentationProvider);
    return freeTierAsync.view(
      data: (mayPresentQuota) {
        if (!mayPresentQuota) return const SizedBox.shrink();
        final statusAsync = ref.watch(freeTierStatusProvider);
        return statusAsync.view(
          data: (status) {
            final remaining = status.messagesRemaining;
            final isLow = remaining <= 2;
            return ChatKeySetupStrip(
              icon: isLow ? AppIcons.warningAmberRounded : AppIcons.autoAwesome,
              message: l10n.freeMessagesRemaining(remaining),
              actionLabel: l10n.setUpApiKeyForMore,
              warning: isLow,
              onAction: _openApiKeySetup,
            );
          },
          loading: () => const SizedBox.shrink(),
          event: LogEvents.uiSectionUnavailable,
          fields: {'section': LogValue.token('chat_free_tier_banner')},
          invisibleBecause:
              'promotional_banner_send_path_reports_admission_failure',
        );
      },
      loading: () => const SizedBox.shrink(),
      event: LogEvents.uiSectionUnavailable,
      fields: {'section': LogValue.token('chat_free_tier_banner_outer')},
      invisibleBecause:
          'promotional_banner_send_path_reports_admission_failure',
    );
  }

  /// "You have the app, now add a key" banner.
  ///
  /// On builds that sell no subscription there is nothing to credit the
  /// unlocked features to, so the copy falls back to the existing neutral
  /// "you'll need an API key" instruction. Flip
  /// `AppConfig.kSubscriptionsEnabled` and the subscription wording returns.
  Widget _buildSubscriptionApiKeyBanner(AppLocalizations l10n) {
    return ChatKeySetupStrip(
      icon: AppIcons.key,
      message: PaywallCopy.showPaidFeatureReminders
          ? l10n.subscriptionRequiresApiKeyDescription
          : l10n.apiKeyRequiredDescription,
      actionLabel: l10n.setUpApiKey,
      onAction: _openApiKeySetup,
    );
  }

  void _openApiKeySetup() {
    Navigator.of(context).push(
      platformPageRoute(
        builder: (_) =>
            const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
  }

  Future<void> _checkFreeTierExhaustion() async {
    if (_freeTierExhaustionDialogShown || _freeTierExhaustionCheckInProgress) {
      return;
    }
    _freeTierExhaustionCheckInProgress = true;

    try {
      final proAccess = ref.read(entitlementAccessProvider).pro;
      if (proAccess != EntitlementDecision.denied) return;

      final hasApiKey = await ref.read(hasAnyApiKeyProvider.future);
      if (hasApiKey) return;
      if (!mounted) return;
      if (await ref.read(freeTierAgentAddedProvider.future)) return;
      if (!mounted) return;

      ref.invalidate(freeTierStatusProvider);
      final status = await ref.read(freeTierStatusProvider.future);
      if (status.availability != FreeTierAvailability.exhausted ||
          await ref.read(freeTierAgentAddedProvider.future)) {
        return;
      }

      if (!mounted) return;
      _freeTierExhaustionDialogShown = true;
      final l10n = AppLocalizations.of(context)!;

      await showAppDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(
            // No trial is sold on these builds, so the exhausted free tier is
            // just "add your own key" — the neutral title already exists.
            PaywallCopy.showPaidFeatureReminders
                ? l10n.freeTrialComplete
                : l10n.apiKeyRequired,
          ),
          content: Text(l10n.freeTrialExhaustedDescription),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            FilledButton(
              onPressed: () {
                Navigator.of(context).pop();
                _openApiKeySetup();
              },
              child: Text(l10n.setUpApiKeyForMore),
            ),
          ],
        ),
      );
    } catch (error, stackTrace) {
      // Snackbar action is auxiliary UI — don't block normal flow.
      AppLogger.instance.event(
        LogEvents.chatFreeTierDialogFailed,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    } finally {
      _freeTierExhaustionCheckInProgress = false;
    }
  }

  VoidCallback? _sendNoticeDismiss;

  void _dismissSendNotice() {
    final dismiss = _sendNoticeDismiss;
    _sendNoticeDismiss = null;
    dismiss?.call();
  }

  void _showChatSenderSnackBar({
    required String message,
    SnackBarKind kind = SnackBarKind.neutral,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    if (!mounted) return;
    _dismissSendNotice();
    // Send errors belong to this route, not the app-wide persistent banner.
    late final VoidCallback dismiss;
    dismiss = AppFeedback.transient(
      context,
      message: message,
      actionLabel: actionLabel,
      onAction: onAction,
      onClosed: () {
        if (identical(_sendNoticeDismiss, dismiss)) _sendNoticeDismiss = null;
      },
    );
    _sendNoticeDismiss = dismiss;
  }

  @override
  void dispose() {
    _dismissSendNotice();
    _uiGeneration++;
    for (final subscription in _uiSubscriptions) {
      subscription.close();
    }
    // Do not let an outgoing route clear a successor's conversation marker.
    if (_conversationId != null &&
        _lifecycle.currentOpenConversationId == _conversationId) {
      _lifecycle.setCurrentConversation(null);
    }
    _statusSubscription?.cancel();
    _statusSubscription = null;
    _scroll.dispose();
    super.dispose();
  }

  /// Listen to streaming UI state without holding it directly. The
  /// controller is the source of truth; chat_screen reads through this
  /// helper so the call sites stay readable.
  ChatStreamingState get _streamingState =>
      ref.read(chatStreamingControllerProvider);

  ChatStreamingController get _streamingController =>
      ref.read(chatStreamingControllerProvider.notifier);

  /// Persist the reasoning elapsed time for the just-finished assistant
  /// message so the Thoughts pill can show "Thought for Xs". The cache is
  /// runtime-only and clears on app restart — acceptable trade-off versus
  /// the alternative of a schema migration for a polish detail.
  void _cacheReasoningDuration(Duration duration) {
    if (duration.inSeconds < 1) return;
    final convId = _conversationId;
    if (convId == null) return;
    // The new assistant message is saved by the streaming service before
    // the completion event; one frame is enough for the messagesProvider
    // stream to surface it. Look up the latest message with reasoning.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        final repo = ref.read(messageRepositoryProvider);
        final messages = await repo.getMessages(convId);
        final candidates = messages.where(
          (m) =>
              m.role == tables.MessageRole.assistant &&
              m.thinkingContent != null &&
              m.thinkingContent!.isNotEmpty,
        );
        if (candidates.isEmpty || !mounted) return;
        final targetId = candidates.last.id;
        final cache = Map<int, Duration>.from(
          ref.read(thinkingDurationCacheProvider),
        );
        cache[targetId] = duration;
        ref.read(thinkingDurationCacheProvider.notifier).state = cache;
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.chatReasoningCacheDegraded,
          fields: {'errorRuntimeType': LogValue.errorType(e)},
          error: e,
          localErrorDetail: true,
        );
      }
    });
  }

  void _cancelStreaming() {
    if (_conversationId != null) {
      final streamingService = ref.read(chatStreamingServiceProvider);
      final conversationId = _conversationId!;
      unawaited(
        runGuardedAction<void>(
          context,
          event: LogEvents.chatStreamSubscriptionCancelDegraded,
          action: () => streamingService.cancelSession(conversationId),
          failureMessage: (l10n) => l10n.failedToSend,
        ),
      );
    }
    _statusSubscription?.cancel();
    _statusSubscription = null;
    _streamingController.reset();
  }

  void _updateSearchState(VoidCallback change) => setState(change);

  void _finishTargetLoad() => setState(() => _targetLoadInProgress = false);

  void _admitConversationRead() => setState(() => _readAdmitted = true);

  @override
  Widget build(BuildContext context) {
    ref.listen(networkStatusProvider, (previous, next) {
      if (next == NetworkStatus.online) _dismissSendNotice();
    });
    final page = _conversationId != null
        ? ref.watch(paginatedMessagesProvider(_conversationId!))
        : null;
    final pageNotifier = _conversationId == null
        ? null
        : ref.read(paginatedMessagesProvider(_conversationId!).notifier);
    void retryMessages() {
      if (_searchTranscriptExpanded && _conversationId != null) {
        ref.invalidate(messagesProvider(_conversationId!));
      } else {
        unawaited(pageNotifier!.refresh());
      }
    }

    void loadOlderMessages() => unawaited(pageNotifier!.loadMoreMessages());
    // Keep the complete lazy transcript after closing find; shrinking it
    // would move the reader. Only text is indexed, never offscreen layout.
    final messagesAsync = _searchTranscriptExpanded && _conversationId != null
        ? ref.watch(messagesProvider(_conversationId!))
        : page?.asAsyncValue;
    if (messagesAsync?.asData case final data?) {
      _recordFirstMessageFrame(data.value.length);
      _currentMessages = chatDisplayMessages(data.value);
    }
    if (!_searchTranscriptExpanded && page != null && pageNotifier != null) {
      _prepareMessageNavigation(page, pageNotifier);
    }
    final selectedModel = ref.watch(selectedModelProvider);
    final hasModel =
        selectedModel != null ||
        (ref.watch(freeTierSelectedOpenRouterProvider) &&
            ref.watch(freeTierOffWithAgentProvider).asData?.value == true);
    final l10n = AppLocalizations.of(context)!;
    final isStreaming = ref.watch(
      chatStreamingControllerProvider.select((state) => state.isStreaming),
    );
    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

    Widget messagesColumn = Column(
      children: [
        if (_isSearching)
          ConversationSearchBar(
            key: ObjectKey(
              widget.searchNavigationTarget ?? widget.scrollToMessageId,
            ),
            messageContents: _searchText.contentsFor(
              _currentMessages ?? const [],
              l10n,
            ),
            initialQuery: _highlightQuery ?? '',
            initialMessageIndex: _currentMessages?.indexWhere(
              (message) =>
                  message.id ==
                  (widget.searchNavigationTarget?.messageId ??
                      widget.scrollToMessageId),
            ),
            initialRange: _initialSearchRange,
            onMatchChanged: (_) {},
            onOccurrenceChanged: _onSearchMatchChanged,
            onQueryChanged: (q) {
              if (q == _highlightQuery) return;
              setState(() => _highlightQuery = q.isEmpty ? null : q);
            },
            onClose: _closeSearch,
          ),
        ChatReadingColumn.measure(child: _buildFreeTierBanner(l10n)),
        if (page != null && page.error != null && page.messages.isNotEmpty)
          page.error!.view(
            data: (_) => const SizedBox.shrink(),
            event: LogEvents.chatMessageListLoadFailed,
            onRetry: retryMessages,
          ),
        Expanded(
          child:
              messagesAsync?.view(
                data: (messages) => messages.isEmpty
                    ? ChatEmptyState(
                        hasModel: hasModel,
                        composerHeight: _composerHeight,
                      )
                    : ChatMessageList(
                        messages: messages,
                        composerHeight: _composerHeight,
                        conversationId: _conversationId,
                        scroll: _scroll,
                        highlightQuery: _highlightQuery,
                        searchNavigationTarget: _searchNavigationTarget,
                        onMessagesComputed: (display) {
                          _currentMessages = display;
                        },
                        hasMoreMessages:
                            !_searchTranscriptExpanded && page!.hasMoreMessages,
                        isLoadingMore: page?.isLoadingMore ?? false,
                        onLoadMore: loadOlderMessages,
                        onTapImage: _onTapImage,
                        onRetryFailedAssistant: _retryFailedAssistantMessage,
                        onDeleteMessage: _handleDeleteMessage,
                        onRegenerateAssistant: _regenerateAssistantMessage,
                        onEditUserMessage: _editUserMessage,
                        historyActionsEnabled: !_historyMutationInProgress,
                        onRefineResearch: _refineResearch,
                        onUiBlockSend: _sendUiBlock,
                        onResumeAgentRun: _resumeAgentRun,
                      ),
                // An opened conversation's first page is still loading: keep
                // the canvas blank. Only a chat this screen started may show
                // the welcome while its first turn is being written.
                loading: () => widget.conversationId == null
                    ? ChatEmptyState(
                        hasModel: hasModel,
                        composerHeight: _composerHeight,
                      )
                    : const SizedBox.expand(),
                event: LogEvents.chatMessageListLoadFailed,
                style: AsyncErrorStyle.panel,
                onRetry: retryMessages,
              ) ??
              ChatEmptyState(
                hasModel: hasModel,
                composerHeight: _composerHeight,
              ),
        ),
      ],
    );

    Widget composerColumn = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasModel &&
            (messagesAsync?.maybeWhen(
                  data: (m) => m.isEmpty,
                  orElse: () => false,
                ) ??
                true))
          const EmptyStatePillRow(),
        ChatInput(
          autofocus: NewChatAutofocus.of(context),
          attachmentOwner: _attachmentOwner,
          onPasteAttachments: isDesktop
              ? () => unawaited(_attachmentHandlers.handleClipboardPaste())
              : null,
          dropTarget: _isDragOver,
          onSend: (content, attachments, {onAccepted}) =>
              _sendText(l10n, content, attachments, onAccepted: onAccepted),
          onSendAudio: (audioPath, attachments, {onAccepted}) =>
              _chatSender.keepPrivateChoice(
                [audioPath, ..._audioPaths(attachments)],
                () => _sendWithFreeTierAdmission(
                  l10n,
                  () => _chatSender.sendAudio(
                    l10n,
                    audioPath,
                    attachments,
                    onAccepted: onAccepted,
                  ),
                ),
              ),
          onStop: _cancelStreaming,
          enabled: !isStreaming && hasModel,
          isLoading: isStreaming,
          modelSelected: hasModel,
          conversationId: _conversationId,
          draftProjectId: _pendingProjectId,
        ),
      ],
    );

    // Messages scroll behind the full-pane composer strip.
    Widget body = Stack(
      children: [
        messagesColumn,
        JumpToLatestOverlay(scroll: _scroll, bottomInset: _composerHeight),
        ChatComposerOverlay(
          onSizeChanged: (size) {
            if (mounted && _composerHeight != size.height) {
              setState(() => _composerHeight = size.height);
            }
          },
          child: composerColumn,
        ),
      ],
    );

    // Wrap with DropTarget on desktop
    if (isDesktop) {
      body = DropTarget(
        onDragDone: (details) async {
          setState(() => _isDragOver = false);
          await _attachmentHandlers.processDroppedFiles(
            details.files.map((f) => f.path).toList(),
          );
        },
        onDragEntered: (_) => setState(() => _isDragOver = true),
        onDragExited: (_) => setState(() => _isDragOver = false),
        child: Stack(
          children: [
            body,
            if (_isDragOver) _buildChatDropOverlay(context, l10n),
          ],
        ),
      );
    }

    final topBar = ChatAppBar(
      onMenuPressed: widget.desktopEmbedded
          ? null
          : () => Navigator.maybePop(context),
      onSearchPressed: _toggleSearch,
      conversationId: _conversationId,
      pendingProjectId: _conversationId == null ? _pendingProjectId : null,
      onPendingProjectChanged: (projectId) {
        if (_conversationId != null) return;
        setState(() => _pendingProjectId = projectId);
      },
      onAgentRunsPressed: _openAgentRunHistory,
    );

    final toolbarHeight = ChatAppBar.preferredHeight(
      context,
      selectedModel: selectedModel,
      showsProject: ChatAppBar.showsProjectFor(
        ref,
        conversationId: _conversationId,
        pendingProjectId: _pendingProjectId,
      ),
    );
    if (widget.desktopEmbedded) {
      // Embedded inside the DesktopChatShell: skip Scaffold so the shell's
      // surrounding chrome owns the window. The shell wraps us in a
      // Material/Scaffold for snackbar + dialog routing.
      return _shortcutScope(
        Column(
          children: [
            SizedBox(height: toolbarHeight, child: topBar),
            Expanded(child: body),
          ],
        ),
      );
    }

    return _shortcutScope(
      Scaffold(
        appBar: PreferredSize(
          preferredSize: Size.fromHeight(toolbarHeight),
          child: topBar,
        ),
        body: body,
      ),
    );
  }

  Future<void> _handleDeleteMessage(Message message) async {
    _dismissSendNotice();
    final confirmed = await _confirmDeleteMessage(context);
    if (!confirmed) return;
    final messageRepo = ref.read(messageRepositoryProvider);
    await messageRepo.deleteMessage(message.id);
  }

  /// Confirm message deletion dialog
  Future<bool> _confirmDeleteMessage(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(l10n.delete),
            content: Text(l10n.deleteMessageConfirm),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l10n.cancel),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                child: Text(l10n.delete),
              ),
            ],
          ),
        ) ??
        false;
  }

  /// Regenerate an ordinary assistant response with the currently selected
  /// model. The originating user row is kept; only its response suffix is
  /// replaced.
  Future<void> _regenerateAssistantMessage(Message assistantMessage) async {
    final conversationId = _conversationId;
    if (conversationId == null ||
        _historyMutationInProgress ||
        _streamingState.isStreaming) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final selectedModel = ref.read(selectedModelProvider);
    if (selectedModel == null) {
      _warnAboveComposer(l10n.pleaseSelectModelFirst);
      return;
    }

    final messageRepo = ref.read(messageRepositoryProvider);
    final messages = await messageRepo.getMessages(conversationId);
    final assistantIndex = messages.indexWhere(
      (message) => message.id == assistantMessage.id,
    );
    if (assistantIndex < 0) {
      _showMessageResendUnavailable(l10n);
      return;
    }

    var userIndex = -1;
    for (var index = assistantIndex - 1; index >= 0; index--) {
      if (messages[index].role == tables.MessageRole.user) {
        userIndex = index;
        break;
      }
    }
    if (userIndex < 0 || !isReplayableChatSuffix(messages, userIndex)) {
      _showMessageResendUnavailable(l10n);
      return;
    }

    final laterCount = messages.length - assistantIndex - 1;
    if (laterCount > 0) {
      final confirmed =
          await showAppDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (dialogContext) => AlertDialog(
              title: Text(l10n.regenerate),
              content: Text(
                l10n.regenerateMessageHistoryWarning(
                  laterCount,
                  selectedModel.name,
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: Text(l10n.cancel),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: Text(l10n.regenerate),
                ),
              ],
            ),
          ) ??
          false;
      if (!confirmed || !mounted) return;
    }

    await _resendUserMessage(messages[userIndex], messages[userIndex].content);
  }

  /// Edit a user message in place, then replace the response suffix through the
  /// same send pipeline used by a new message.
  Future<void> _editUserMessage(Message userMessage) async {
    final conversationId = _conversationId;
    if (conversationId == null ||
        _historyMutationInProgress ||
        _streamingState.isStreaming) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final selectedModel = ref.read(selectedModelProvider);
    if (selectedModel == null) {
      _warnAboveComposer(l10n.pleaseSelectModelFirst);
      return;
    }

    final messageRepo = ref.read(messageRepositoryProvider);
    final messages = await runGuardedAction<List<Message>>(
      context,
      event: LogEvents.chatMessageEditLoadFailed,
      within: InteractionBudgets.storage,
      action: () => messageRepo.getMessages(conversationId),
      failureMessage: (l10n) => l10n.couldNotLoadThisSection,
    );
    if (messages == null) return;

    final userIndex = messages.indexWhere(
      (message) => message.id == userMessage.id,
    );
    if (userIndex < 0 || !isReplayableChatSuffix(messages, userIndex)) {
      _showMessageResendUnavailable(l10n);
      return;
    }

    final laterCount = messages.length - userIndex - 1;
    if (!mounted) return;
    final editedContent = await showAppDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => EditMessageDialog(
        initialContent: userMessage.content,
        selectedModelName: selectedModel.name,
        laterMessageCount: laterCount,
      ),
    );

    if (editedContent == null || !mounted) return;
    final resent = await _resendUserMessage(userMessage, editedContent);
    if (!resent && mounted && _conversationId == conversationId) {
      ref.read(composerInsertProvider.notifier).state = editedContent;
    }
  }

  Future<bool> _resendUserMessage(Message userMessage, String content) async {
    if (_historyMutationInProgress || _streamingState.isStreaming) return false;
    final l10n = AppLocalizations.of(context)!;
    final attachments = await _pickedAttachmentsForResend(userMessage.id, l10n);
    if (attachments == null || !mounted) return false;

    setState(() => _historyMutationInProgress = true);
    try {
      return await _sendText(
        l10n,
        content,
        attachments,
        resendUserMessageId: userMessage.id,
      );
    } finally {
      if (mounted) setState(() => _historyMutationInProgress = false);
    }
  }

  Future<List<PickedAttachment>?> _pickedAttachmentsForResend(
    int messageId,
    AppLocalizations l10n,
  ) async {
    final attachmentRepo = ref.read(attachmentRepositoryProvider);
    final rows = await runGuardedAction<List<Attachment>>(
      context,
      event: LogEvents.chatMessageResendAttachmentsLoadFailed,
      within: InteractionBudgets.storage,
      action: () => attachmentRepo.getAttachmentsForMessage(messageId),
      failureMessage: (l10n) => l10n.couldNotLoadThisSection,
    );
    if (rows == null || !mounted) return null;

    if (rows.any(
      (attachment) =>
          attachment.type != tables.AttachmentType.image &&
          attachment.type != tables.AttachmentType.document,
    )) {
      _warnAboveComposer(l10n.messageResendUnsupportedAttachments);
      return null;
    }

    return rows
        .map(
          (attachment) => PickedAttachment(
            path: attachment.filePath,
            name: attachment.fileName,
            size: attachment.fileSize,
            mimeType: attachment.mimeType ?? 'application/octet-stream',
            type: attachment.type == tables.AttachmentType.image
                ? AttachmentType.image
                : AttachmentType.document,
          ),
        )
        .toList();
  }

  void _warnAboveComposer(String message) => AppFeedback.warning(
    context,
    message,
    placement: ToastPlacement.aboveComposer,
  );

  void _showMessageResendUnavailable(AppLocalizations l10n) {
    if (!mounted) return;
    _warnAboveComposer(l10n.messageResendUnavailable);
  }

  bool _uiBlockSending = false;

  Future<bool> _sendUiBlock(String text) async {
    final conversationId = _conversationId;
    if (conversationId == null ||
        text.trim().isEmpty ||
        _uiBlockSending ||
        _historyMutationInProgress ||
        _streamingState.isStreaming ||
        ref.read(runtimeTurnStateProvider(conversationId)).value?.active !=
            false) {
      return false;
    }
    _uiBlockSending = true;
    try {
      return await _sendText(AppLocalizations.of(context)!, text, const []);
    } finally {
      _uiBlockSending = false;
    }
  }

  Future<void> _resumeAgentRun(String parentRunSyncId, String task) async {
    if (_conversationId == null || task.trim().isEmpty) return;
    final l10n = AppLocalizations.of(context)!;
    await _sendText(l10n, task.trim(), const []);
  }

  Future<void> _openAgentRunHistory() async {
    ref.read(agentEngagementProvider)('run_inbox_opened');
    final conversationId = _conversationId;
    if (conversationId == null) return;
    await AgentRunHistorySheet.show(
      context: context,
      conversationId: conversationId,
    );
  }

  /// Run additional research based on user refinement and
  /// send results as a new message.
  Future<void> _refineResearch(int messageId, String refinement) async {
    if (_conversationId == null || _streamingState.isStreaming) return;

    final messageRepo = ref.read(messageRepositoryProvider);
    final message = await messageRepo.getMessage(messageId);
    if (message == null || message.requestMetadata == null) {
      return;
    }

    Map<String, dynamic> meta;
    try {
      meta = jsonDecode(message.requestMetadata!) as Map<String, dynamic>;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatMessageMetadataParseDegraded,
        fields: {'message': LogValue.ref(LogRef.rowId(messageId))},
        error: error,
        stackTrace: stackTrace,
      );
      // Malformed metadata — skip silently, UI shows N/A.
      return;
    }

    final agentRunSyncId = meta['agentRunSyncId'] as String?;
    if (agentRunSyncId == null || agentRunSyncId.trim().isEmpty) return;
    if (!mounted) return;

    final run = await ref
        .read(agentRunRepositoryProvider)
        .getRunBySyncId(agentRunSyncId);
    if (run == null || run.conversationId != _conversationId) return;

    if (!mounted) return;
    final selectedModel = ref.read(selectedModelProvider);
    final l10n = AppLocalizations.of(context)!;
    if (selectedModel == null) {
      _warnAboveComposer(l10n.pleaseSelectModelFirst);
      return;
    }
    // Only a build that sells Pro may refuse for the lack of it.
    if (!ref.read(effectiveProProvider) &&
        PaywallCopy.showPaidFeatureReminders) {
      _warnAboveComposer(l10n.agentModeRequiresPro);
      return;
    }
    if (selectedModel.provider != ApiProviderType.openRouter &&
        selectedModel.provider != ApiProviderType.chatGpt) {
      _warnAboveComposer(l10n.agentUnsupportedModelProvider);
      return;
    }
    if (!selectedModel.supportsTools) {
      _warnAboveComposer(l10n.agentUnsupportedModelTools);
      return;
    }

    AppLogger.instance.event(
      LogEvents.chatResearchRefinementStarted,
      fields: {
        'messageId': LogValue.ref(LogRef.rowId(messageId)),
        'instructionLength': LogValue.count(refinement.length),
      },
    );

    // Legacy answer rows are empty, so their saved report must travel in the
    // new turn. V2 runs already have their report in the chat transcript.
    await _sendText(
      l10n,
      run.runType == 'agent_v2'
          ? refinement
          : buildLegacyAgentContinuationText(
              run: run,
              userQuery: refinement,
              l10n: l10n,
            ),
      const [],
    );
  }

  Future<void> _retryFailedAssistantMessage(Message failedMessage) async {
    _dismissSendNotice();
    final l10n = AppLocalizations.of(context)!;
    await _sendWithFreeTierAdmission(l10n, () async {
      await _chatSender.retryMessage(l10n, failedMessage);
      return true;
    });
  }
}

Widget _buildChatDropOverlay(BuildContext context, AppLocalizations l10n) {
  final colorScheme = Theme.of(context).colorScheme;
  return Positioned.fill(
    child: Container(
      color: colorScheme.primary.withValues(alpha: 0.1),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: colorScheme.primary,
              width: 2,
              strokeAlign: BorderSide.strokeAlignOutside,
            ),
            boxShadow: [
              BoxShadow(
                color: colorScheme.primary.withValues(alpha: 0.2),
                blurRadius: 20,
                spreadRadius: 5,
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                AppIcons.fileUploadOutlined,
                size: 48,
                color: colorScheme.primary,
              ),
              const SizedBox(height: 16),
              Text(
                l10n.dropFilesHere,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
