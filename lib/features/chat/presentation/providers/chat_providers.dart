// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/performance/ui_work_context.dart';
import 'package:flutter/foundation.dart' show listEquals;
import '../../data/conversation_store_watch.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/providers/conversation_list_provider.dart';
import 'conversation_list_ports.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../workspace/data/workspace_storage_paths.dart';

import '../../../../core/utils/markdown_plain_text.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../shared/providers/app_localizations_provider.dart';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart' show MessageRole, MessageStatus;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../agent/domain/agent_permission.dart';
import '../../../settings/data/repositories/cost_event_repository.dart';
import '../../../hermes/hermes_channel_rename.dart';
import '../../../hermes/hermes_chat_lifecycle.dart';
import '../../../hermes/hermes_conversation_gateway_mode_provider.dart';
import '../../../hermes/hermes_management_controller.dart';
import '../../../hermes/hermes_conversation_address.dart';
import '../../../hermes/hermes_conversation_repository.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/log_events.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../data/providers/conversation_record_reader_provider.dart';
import '../../data/repositories/conversation_repository_impl.dart';
import '../../data/repositories/message_repository_impl.dart';
import '../../domain/conversation_commands.dart';
import '../../domain/math_preview_text.dart';
import '../../domain/repositories/conversation_repository.dart';
import '../../domain/repositories/message_repository.dart';

/// Clock used by chat presentation for greetings, separators, recent-message
/// animation decisions, and conversation-list relative timestamps. Tests and
/// goldens can override it so those surfaces stay deterministic without
/// changing production behavior.
///
/// Keep this the single chat presentation clock: a second one would let a test
/// override one surface and not the other, rendering timestamps that disagree
/// within the same frame.
///
/// The value follows the device's local wall clock while the app is running:
/// it is recomputed on every minute boundary by [chatClockTickProvider], so a
/// session that stays open across noon, 18:00 or midnight re-renders with the
/// greeting, day separators and relative timestamps the new time calls for.
final chatNowProvider = Provider.autoDispose<DateTime>(
  (ref) =>
      ref.watch(chatClockTickProvider).value ?? ref.watch(chatClockProvider)(),
);

/// Injected wall clock. Returns local time; overridden in tests so the chat
/// surfaces can be rendered at an arbitrary hour without waiting for one.
///
/// Widgets must not read this directly — they read [chatNowProvider], which
/// also carries the minute tick.
final chatClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Minute-resolution surfaces subscribe through [chatNowProvider].
final chatClockTickProvider = StreamProvider.autoDispose<DateTime>(
  (ref) => ref.watch(chatMinuteTicksProvider),
);

/// One aligned timer for all chat surfaces. Day separators filter this stream
/// before notifying Riverpod, so unchanged labels never request a frame.
///
/// Each emission is scheduled against the clock rather than with a fixed
/// [Timer.periodic], so the tick stays aligned with the wall clock instead of
/// drifting by the accumulated latency of previous ticks. The timer is
/// cancelled when the last listener goes away and when the provider is
/// disposed, so an idle container holds no pending work.
final chatMinuteTicksProvider = Provider.autoDispose<Stream<DateTime>>((ref) {
  final clock = ref.watch(chatClockProvider);
  final controller = StreamController<DateTime>.broadcast();
  Timer? timer;

  void scheduleNext() {
    timer = Timer(durationUntilNextMinute(clock()), () {
      if (controller.isClosed) return;
      controller.add(clock());
      scheduleNext();
    });
  }

  controller
    ..onListen = scheduleNext
    ..onCancel = () {
      timer?.cancel();
      timer = null;
    };

  ref.onDispose(() {
    timer?.cancel();
    unawaited(controller.close());
  });

  return controller.stream;
});

/// Time left until the next whole minute of [now].
///
/// Always in `(0, 1min]`: exactly on a boundary the answer is a full minute,
/// never zero, so the ticker cannot spin.
Duration durationUntilNextMinute(DateTime now) {
  final elapsed = Duration(
    seconds: now.second,
    milliseconds: now.millisecond,
    microseconds: now.microsecond,
  );
  return const Duration(minutes: 1) - elapsed;
}

/// Which greeting the local wall clock calls for.
///
/// Boundaries are read from local time: a clock injected in UTC is converted
/// first, so the greeting always matches the hour the user sees on the device.
enum ChatGreetingPeriod {
  night,
  morning,
  afternoon,
  evening;

  /// Selects the period for an hour of the local day (`0`-`23`).
  static ChatGreetingPeriod forHour(int hour) {
    if (hour < 5) return ChatGreetingPeriod.night;
    if (hour < 12) return ChatGreetingPeriod.morning;
    if (hour < 18) return ChatGreetingPeriod.afternoon;
    return ChatGreetingPeriod.evening;
  }
}

/// Greeting period for the current chat clock, in the device's local time.
final chatGreetingPeriodProvider = Provider<ChatGreetingPeriod>(
  (ref) =>
      ChatGreetingPeriod.forHour(ref.watch(chatNowProvider).toLocal().hour),
);

/// Acquired attachments for one exact composer, never a process-wide inbox.
final pendingPasteAttachmentsProvider = NotifierProvider.autoDispose
    .family<PendingPasteAttachmentsNotifier, List<PickedAttachment>, Object>(
      PendingPasteAttachmentsNotifier.new,
    );

/// Composer-owned attachments, cleared when local-data access changes.
class PendingPasteAttachmentsNotifier extends Notifier<List<PickedAttachment>> {
  PendingPasteAttachmentsNotifier(Object _);

  List<AttachmentRejection> _rejections = const [];

  @override
  List<PickedAttachment> build() {
    ref.watch(localDataIdentityProvider);
    ref.watch(localDataPartitionAccessProvider);
    _rejections = const [];
    return [];
  }

  /// Delivers one acquisition round in a single write, so the composer shows
  /// one notice for the refused files and the accepted ones together.
  void deliver(
    List<PickedAttachment> attachments,
    List<AttachmentRejection> rejections,
  ) {
    _rejections = List.unmodifiable(rejections);
    state = [...attachments];
  }

  /// The refusals of the last delivered round; each round is read once.
  List<AttachmentRejection> takeRejections() {
    final rejections = _rejections;
    _rejections = const [];
    return rejections;
  }

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  List<PickedAttachment> get state => super.state;

  @override
  set state(List<PickedAttachment> value) => super.state = value;

  @override
  bool updateShouldNotify(
    List<PickedAttachment> previous,
    List<PickedAttachment> next,
  ) => !identical(previous, next);
}

/// Provider for conversation repository
/// Injects SyncQueueManager for soft delete support when sync is enabled
/// Injects SyncService for immediate lastReadAt sync across devices
final conversationRepositoryProvider = Provider<ConversationRepository>((ref) {
  final db = ref.watch(databaseProvider);
  final syncQueueManager = ref.watch(syncQueueManagerProvider);
  final syncService = ref.watch(syncServiceProvider);
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  final generation = admission.graphGeneration;
  return ConversationRepositoryImpl(
    db,
    syncQueueManager,
    syncService,
    () => WorkspaceStoragePaths.forIdentity(
      db.localDataIdentity,
      admission: admission,
      admissionGeneration: generation,
    ),
  );
});

final conversationCommandsProvider = Provider<ConversationCommands>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final barrier = ref.watch(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.graphGeneration;
  final hasSavedIdentity = ref.watch(
    hermesConversationHasDurableIdentityProvider,
  );
  Future<bool> usesDurableMutations(int id) async {
    final negotiated =
        ref.read(hermesConversationThreadsNegotiatedProvider) == true;
    final durable = negotiated || await hasSavedIdentity(id);
    if (!ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        !barrier.isCurrentGeneration(identity, generation)) {
      throw StateError('conversation_owner_changed');
    }
    return durable;
  }

  final deletes = <int, Future<void>>{};

  return KindAwareConversationCommands(
    localRepository: () => ref.read(conversationRepositoryProvider),
    hermesRepository: () => ref.read(hermesMessengerRepositoryProvider),
    hermesRenamer: () => ref.read(hermesChannelRenamerProvider),
    hermesConversationRename: (id, title) async {
      if (!await usesDurableMutations(id)) return false;
      final result = await ref
          .read(conversationListPortProvider)!
          .rename(id, title);
      if (result == ConversationMutationOutcome.rejected) {
        throw StateError('conversation_mutation_rejected');
      }
      return true;
    },
    hermesConversationDelete: (id) => deletes.putIfAbsent(
      id,
      () =>
          _deleteHermes(
            ref,
            id,
            identity,
            barrier,
            generation,
            usesDurableMutations,
          ).whenComplete(() {
            deletes.remove(id);
          }),
    ),
  );
});

Future<void> _deleteHermes(
  Ref ref,
  int id,
  LocalDataIdentity identity,
  LocalDataWorkAdmissionBarrier barrier,
  int generation,
  Future<bool> Function(int) usesDurableMutations,
) async {
  final cancelled = Completer<void>();
  bool isCurrent() =>
      !cancelled.isCompleted &&
      ref.mounted &&
      barrier.isCurrentGeneration(identity, generation) &&
      ref.read(localDataIdentityProvider) == identity &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;
  void requireCurrent() {
    if (!isCurrent()) {
      throw const AsyncOperationCancelledException(
        'conversation_owner_changed',
      );
    }
  }

  requireCurrent();
  final lease = barrier.acquire(identity);
  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
  }

  final removeCloseHook = barrier.addCloseHook(() async => cancel());
  final removeDisposeHook = ref.onDispose(cancel);
  final partition = ref.listen(localDataPartitionAccessProvider, (_, next) {
    if (next != LocalDataPartitionAccess.ready) cancel();
  });
  final phases = ref.read(conversationDeletePhasesProvider.notifier);
  void phase(ConversationDeletePhase? value) {
    if (ref.mounted) phases.set(id, value);
  }

  var encrypted = false;
  try {
    phase(ConversationDeletePhase.submitting);
    await deleteHermesChat(
      conversationId: id,
      repository: ref.read(hermesMessengerRepositoryProvider),
      usesE2e: (id) async =>
          encrypted = await ref.read(hermesConversationUsesE2eProvider)(id),
      boundDurableDelete: false,
      remoteDeleteAvailable: ref.read(
        hermesConversationDeleteRemoteAvailableProvider,
      ),
      usesDurableDelete: usesDurableMutations,
      requireCurrent: requireCurrent,
      deleteConversation: (id) async {
        // E2E pairing only authorizes its own gateway. Legacy mutations
        // still require this partition's signed-in owner.
        if (!identity.isAuthenticated && !encrypted) {
          throw const HermesChatActionException.rejected();
        }
        requireCurrent();
        final result = await ref
            .read(conversationListActionsProvider)
            .delete(
              id,
              allowAdmissionWait: !encrypted,
              ownerIsCurrent: isCurrent,
              ownerCancelled: cancelled.future,
              onWaiting: () =>
                  phase(ConversationDeletePhase.waitingForAdmission),
              onSubmitting: () => phase(ConversationDeletePhase.submitting),
            );
        if (result.outcome == HermesConversationOutcome.rejected &&
            result.code != 'conversation_mutation_rejected') {
          throw HermesConversationDeleteException(
            result.outcome,
            reason: result.code,
            stage: result.stage,
            routeCondition: result.routeCondition,
          );
        }
        return result.outcome;
      },
      deleteChannel: (gatewayId, channelId) async {
        // Keep this auto-disposed controller alive only for this operation.
        final subscription = ref.listen(
          hermesManagementControllerProvider,
          (_, _) {},
        );
        try {
          return await ref
              .read(hermesManagementControllerProvider.notifier)
              .deleteChannel(gatewayId, channelId);
        } finally {
          subscription.close();
        }
      },
    );
    requireCurrent();
    await _collectDeletedHermesMedia(ref, id);
  } finally {
    phase(null);
    removeCloseHook();
    removeDisposeHook();
    partition.close();
    cancel();
    lease.release();
  }
}

Future<void> _collectDeletedHermesMedia(Ref ref, int id) async {
  // SQL deletion has committed. Vault collection has its own durable
  // receipts and may retry on recovery without resurrecting the chat.
  try {
    await runHermesChatAction<void>(
      conversationId: id,
      operation: 'delete_local_media',
      action: ref.read(hermesDeletedConversationMediaCollectorProvider),
    );
  } on Object catch (error) {
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionDegraded,
      fields: {
        'operation': LogValue.token('delete_local_media'),
        'conversationId': LogValue.ref(LogRef.rowId(id)),
        'reason': LogValue.token('vault_recovery_required'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          AppErrorCode.hermesDeleteMediaCleanupFailed,
        ),
      },
    );
  }
}

/// The old row Archive action stored this flag only on this device.
/// Restore must observe it without subscribing the transcript to the full list.
final hermesChatLocallyArchivedProvider = StreamProvider.autoDispose
    .family<bool, int>((ref, id) {
      final db = ref.watch(databaseProvider);
      final query = db.select(db.conversationListStates)
        ..where((row) => row.conversationId.equals(id));
      return watchConversationStore(
        db,
        TableUpdateQuery.onTable(db.conversationListStates),
        () => runHermesChatAction(
          conversationId: id,
          operation: 'load_local_archive',
          action: () async {
            final archived =
                (await query.getSingleOrNull())?.archivedAt != null;
            AppLogger.instance.event(
              LogEvents.apiHermesPathObserved,
              fields: {
                'operation': LogValue.token('load_local_archive'),
                'conversationId': LogValue.count(id),
                'archived': LogValue.flag(archived),
              },
            );
            return archived;
          },
        ),
        equivalent: (previous, next) => previous == next,
        failureEvent: LogEvents.uiHermesChatActionDegraded,
        failureCode: AppErrorCode.asyncReadFailed,
      );
    });

/// Provider for message repository
/// Injects SyncQueueManager for sync support when sync is enabled
final messageRepositoryProvider = Provider<MessageRepository>((ref) {
  final db = ref.watch(databaseProvider);
  final syncQueueManager = ref.watch(syncQueueManagerProvider);
  return MessageRepositoryImpl(db, syncQueueManager);
});

/// Stream provider for all conversations
final conversationsProvider = StreamProvider.autoDispose<List<Conversation>>((
  ref,
) {
  final repository = ref.watch(conversationRepositoryProvider);
  return repository.watchAllConversations();
});

/// Stream provider for bookmarked conversations
final bookmarkedConversationsProvider =
    StreamProvider.autoDispose<List<Conversation>>((ref) {
      final repository = ref.watch(conversationRepositoryProvider);
      return repository.watchBookmarkedConversations();
    });

/// Stream provider for messages in a specific conversation
final messagesProvider = StreamProvider.autoDispose.family<List<Message>, int>((
  ref,
  conversationId,
) {
  final repository = ref.watch(messageRepositoryProvider);
  return repository.watchMessages(conversationId);
});

/// One-line preview of the latest message in a conversation, for the
/// conversations-list rows. Ordinary updates read one row; empty cancelled
/// turns look back at up to 20 messages. Previews collapse newlines, show TeX
/// math as readable text and trim to 80 graphemes. Returns null for no
/// messages or an empty live answer.
final lastMessagePreviewProvider = StreamProvider.autoDispose
    .family<String?, int>((ref, conversationId) {
      final repository = ref.watch(messageRepositoryProvider);
      final l10n = ref.watch(appLocalizationsProvider);
      return repository.watchLatestMessageContent(conversationId).asyncMap((
        content,
      ) async {
        if (content == null) return null;
        if (content.trim().isEmpty) {
          // Read history only for empty rows. Ordinary list updates still read
          // one row, and a blank live answer must never be labelled stopped.
          final recent = await repository.getMessagesPaginated(
            conversationId,
            limit: 20,
          );
          if (recent.isEmpty || recent.last.status != MessageStatus.cancelled) {
            return null;
          }
          for (final message in recent.reversed) {
            if (message.role != MessageRole.user &&
                message.role != MessageRole.assistant) {
              continue;
            }
            final previous = chatPreviewText(message.content);
            if (previous != null) return previous;
          }
          return l10n.generationStopped;
        }
        final preview = chatPreviewText(content);
        if (preview == null &&
            content.trim().isNotEmpty &&
            markdownToPlainText(content).isNotEmpty) {
          return l10n.message;
        }
        return preview;
      }).distinct();
    });

/// State for paginated messages
class PaginatedMessagesState {
  final List<Message> messages;
  final bool isLoadingInitial;
  final bool isLoadingMore;
  final bool hasMoreMessages;
  final MessagePageCursor? oldestMessageCursor;

  /// Retained for the future consumer; never log or render the raw exception.
  final AsyncError<void>? error;

  const PaginatedMessagesState({
    this.messages = const [],
    this.isLoadingInitial = false,
    this.isLoadingMore = false,
    this.hasMoreMessages = true,
    this.oldestMessageCursor,
    this.error,
  });

  AsyncValue<List<Message>> get asAsyncValue {
    if (isLoadingInitial) return const AsyncLoading<List<Message>>();
    if (error case final failure? when messages.isEmpty) {
      return AsyncError<List<Message>>(failure.error, failure.stackTrace);
    }
    return AsyncData<List<Message>>(messages);
  }

  PaginatedMessagesState copyWith({
    List<Message>? messages,
    bool? isLoadingInitial,
    bool? isLoadingMore,
    bool? hasMoreMessages,
    MessagePageCursor? oldestMessageCursor,
    AsyncError<void>? error,
    bool clearError = false,
  }) {
    return PaginatedMessagesState(
      messages: messages ?? this.messages,
      isLoadingInitial: isLoadingInitial ?? this.isLoadingInitial,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      hasMoreMessages: hasMoreMessages ?? this.hasMoreMessages,
      oldestMessageCursor: oldestMessageCursor ?? this.oldestMessageCursor,
      error: clearError ? null : error ?? this.error,
    );
  }
}

/// Notifier for paginated messages
class PaginatedMessagesNotifier extends Notifier<PaginatedMessagesState> {
  PaginatedMessagesNotifier(this._conversationId);

  late MessageRepository _repository;
  late Stream<List<Message>> Function(int, MessagePageCursor?) _watchWindow;
  StreamSubscription<List<Message>>? _windowSubscription;
  final int _conversationId;
  static const int _pageSize = 50;
  int _generation = 0;
  int _windowGeneration = 0;

  @override
  PaginatedMessagesState build() {
    _repository = ref.watch(messageRepositoryProvider);
    _watchWindow = ref.watch(messageWindowWatchProvider);
    final generation = ++_generation;
    ref.onDispose(() {
      ++_generation;
      ++_windowGeneration;
      unawaited(_windowSubscription?.cancel());
    });
    // The guarded loader retains failures and always awaits before publishing,
    // so even synchronous repository throws cannot write during build.
    unawaited(_loadInitialMessages(_repository, generation));
    return const PaginatedMessagesState(isLoadingInitial: true);
  }

  bool _isCurrent(int generation) => ref.mounted && generation == _generation;

  Future<void> _loadInitialMessages(
    MessageRepository repository,
    int generation,
  ) async {
    // guard turns repository failures into inspectable values, including
    // stale failures. It does not cancel the underlying database work.
    final result = await AsyncValue.guard(() async {
      final messages = await repository.getMessagesPaginated(
        _conversationId,
        limit: _pageSize,
      );
      if (!_isCurrent(generation)) return null;
      final totalCount = await repository.getMessageCount(_conversationId);
      if (!_isCurrent(generation)) return null;
      return PaginatedMessagesState(
        messages: messages,
        hasMoreMessages: messages.length < totalCount,
        oldestMessageCursor: messages.isNotEmpty
            ? MessagePageCursor.fromMessage(messages.first)
            : null,
      );
    });
    if (!_isCurrent(generation)) return;
    result.when(
      data: (next) {
        if (next != null) {
          state = next;
          _subscribeToWindow(next.oldestMessageCursor, generation);
        }
      },
      error: (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('chat_providers'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );

        state = state.copyWith(
          isLoadingInitial: false,
          hasMoreMessages: false,
          error: AsyncError<void>(error, stackTrace),
        );
      },
      loading: () {},
    );
  }

  /// Watches the loaded window from [cursor] onward. A null [cursor] means
  /// the conversation had no rows when it was loaded, so the whole
  /// conversation is the window: a new chat's screen loads before the
  /// runtime writes the first turn, and those rows must still arrive.
  void _subscribeToWindow(MessagePageCursor? cursor, int generation) {
    final windowGeneration = ++_windowGeneration;
    unawaited(_windowSubscription?.cancel());
    _windowSubscription = null;
    _windowSubscription = _watchWindow(_conversationId, cursor).listen(
      (messages) {
        if (!_isCurrent(generation) || windowGeneration != _windowGeneration) {
          return;
        }
        state = state.copyWith(messages: messages, clearError: true);
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('chat_providers'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );

        if (!_isCurrent(generation) || windowGeneration != _windowGeneration) {
          return;
        }
        state = state.copyWith(error: AsyncError<void>(error, stackTrace));
      },
    );
  }

  Future<void> loadMoreMessages() async {
    if (!ref.mounted) return;
    if (state.isLoadingInitial ||
        state.isLoadingMore ||
        !state.hasMoreMessages) {
      return;
    }

    final repository = _repository;
    final generation = _generation;
    final cursor = state.oldestMessageCursor;
    state = state.copyWith(isLoadingMore: true, clearError: true);

    final result = await AsyncValue.guard(
      () => repository.getMessagesPaginated(
        _conversationId,
        limit: _pageSize,
        before: cursor,
      ),
    );
    if (!_isCurrent(generation)) return;
    result.when(
      data: (olderMessages) {
        if (olderMessages.isEmpty) {
          state = state.copyWith(isLoadingMore: false, hasMoreMessages: false);
          return;
        }
        final byId = <int, Message>{
          for (final message in olderMessages) message.id: message,
          for (final message in state.messages) message.id: message,
        };
        final merged = byId.values.toList()
          ..sort((a, b) {
            final time = a.createdAt.compareTo(b.createdAt);
            return time != 0 ? time : a.id.compareTo(b.id);
          });
        state = PaginatedMessagesState(
          messages: merged,
          hasMoreMessages: olderMessages.length == _pageSize,
          oldestMessageCursor: MessagePageCursor.fromMessage(
            olderMessages.first,
          ),
        );
        _subscribeToWindow(state.oldestMessageCursor, generation);
      },
      error: (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('chat_providers'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );

        state = state.copyWith(
          isLoadingMore: false,
          error: AsyncError<void>(error, stackTrace),
        );
      },
      loading: () {},
    );
  }

  /// Loads older keyset pages until a search result is present or exhausted.
  Future<bool> loadUntilMessage(int messageId) async {
    while (ref.mounted &&
        !state.messages.any((message) => message.id == messageId) &&
        state.hasMoreMessages) {
      if (state.isLoadingInitial || state.isLoadingMore) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        continue;
      }
      await loadMoreMessages();
      if (state.error != null) return false;
    }
    return ref.mounted &&
        state.messages.any((message) => message.id == messageId);
  }

  /// Add a new message to the end (for real-time updates)
  void addMessage(Message message) {
    final byId = <int, Message>{
      for (final current in state.messages) current.id: current,
      message.id: message,
    };
    final messages = byId.values.toList()
      ..sort((a, b) {
        final time = a.createdAt.compareTo(b.createdAt);
        return time != 0 ? time : a.id.compareTo(b.id);
      });
    state = state.copyWith(messages: messages);
  }

  /// Refresh all messages
  Future<void> refresh() {
    if (!ref.mounted) return Future<void>.value();
    final generation = ++_generation;
    ++_windowGeneration;
    unawaited(_windowSubscription?.cancel());
    _windowSubscription = null;
    final repository = _repository;
    state = const PaginatedMessagesState(isLoadingInitial: true);
    return _loadInitialMessages(repository, generation);
  }
}

/// Watches only the loaded keyset window. The boundary expands as older pages
/// are requested; Drift then reports edits, deletions, and new tail rows.
/// A null `oldest` watches the whole conversation (its first page was empty).
final messageWindowWatchProvider =
    Provider<Stream<List<Message>> Function(int, MessagePageCursor?)>((ref) {
      final db = ref.watch(databaseProvider);
      return (conversationId, oldest) {
        final query = db.select(db.messages)
          ..where((t) => t.conversationId.equals(conversationId))
          ..where((t) => t.isDeleted.equals(false));
        if (oldest != null) {
          query.where(
            (t) =>
                t.createdAt.isBiggerThanValue(oldest.createdAt) |
                (t.createdAt.equals(oldest.createdAt) &
                    t.id.isBiggerOrEqualValue(oldest.id)),
          );
        }
        query.orderBy([
          (t) => OrderingTerm.asc(t.createdAt),
          (t) => OrderingTerm.asc(t.id),
        ]);
        return watchConversationStore(
          db,
          TableUpdateQuery.onTable(db.messages),
          query.get,
          equivalent: listEquals,
          failureEvent: LogEvents.chatMessageListLoadFailed,
          failureCode: AppErrorCode.asyncReadFailed,
          workKind: UiWorkKind.transcriptQuery,
        );
      };
    });

/// Provider for paginated messages
final paginatedMessagesProvider = NotifierProvider.autoDispose
    .family<PaginatedMessagesNotifier, PaginatedMessagesState, int>(
      PaginatedMessagesNotifier.new,
    );

/// Provider for a single conversation
final conversationProvider = FutureProvider.family<Conversation?, int>((
  ref,
  id,
) {
  final repository = ref.watch(conversationRepositoryProvider);
  return repository.getConversation(id);
});

/// Live row used where kind, title, and delete state control mounted UI.
final liveConversationProvider = StreamProvider.autoDispose
    .family<Conversation?, int>((ref, id) {
      final reader = ref.watch(conversationRecordReaderProvider);
      return reader.watchConversation(id);
    });

/// Stream provider for conversations in a specific folder
final conversationsByFolderProvider = StreamProvider.autoDispose
    .family<List<Conversation>, int>((ref, folderId) {
      final repository = ref.watch(conversationRepositoryProvider);
      return repository.watchConversationsByFolder(folderId);
    });

/// Stream provider for conversations attached to a specific local project.
final conversationsByProjectProvider = StreamProvider.autoDispose
    .family<List<Conversation>, int>((ref, projectId) {
      final repository = ref.watch(conversationRepositoryProvider);
      return repository.watchConversationsByProject(
        projectId,
        hideEmptyAgentChats: true,
      );
    });

/// Stream provider for conversations without a folder
final conversationsWithoutFolderProvider =
    StreamProvider.autoDispose<List<Conversation>>((ref) {
      final repository = ref.watch(conversationRepositoryProvider);
      return repository.watchConversationsWithoutFolder();
    });

// All three snapshots share commit invalidation: refreshing only total cost
// would leave the independently cached search component and message totals old.
// The store watcher subscribes before its first emission, closing the initial
// read/subscribe race for sync and runtime-v2 commits alike.
final _conversationStatisticsRevisionProvider = StreamProvider.autoDispose<int>(
  (ref) {
    final db = ref.watch(databaseProvider);
    var revision = 0;
    return watchConversationStore(
      db,
      TableUpdateQuery.allOf([
        TableUpdateQuery.onTable(db.conversations),
        TableUpdateQuery.onTable(db.messages),
        TableUpdateQuery.onTable(db.costEvents),
      ]),
      () async => revision++,
      failureEvent: LogEvents.chatMessageListLoadFailed,
      failureCode: AppErrorCode.asyncReadFailed,
    );
  },
);

/// Provider for conversation cost (total cost of all messages in a conversation).
///
/// Uses the immutable cost_events ledger (keyed by conversationSyncId)
/// so that deleting messages never reduces the displayed cost.
/// Falls back to legacy message-based query for old conversations
/// without a syncId.
final conversationCostProvider = FutureProvider.autoDispose.family<double, int>(
  (ref, conversationId) async {
    ref.watch(_conversationStatisticsRevisionProvider);
    final db = ref.watch(databaseProvider);
    final costRepo = ref.watch(costEventRepositoryProvider);
    final msgRepo = ref.watch(messageRepositoryProvider);
    final conv = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(conversationId))).getSingleOrNull();

    if (conv?.syncId != null && conv!.syncId!.isNotEmpty) {
      return costRepo.getConversationCost(
        conv.syncId!,
        localConversationId: conversationId,
      );
    }

    // Fallback for conversations without syncId
    return msgRepo.getConversationCost(conversationId);
  },
);

/// Provider for conversation search cost (total web search cost).
///
/// Same strategy as conversationCostProvider — prefer cost_events,
/// fall back to message-based query.
final conversationSearchCostProvider = FutureProvider.autoDispose
    .family<double, int>((ref, conversationId) async {
      ref.watch(_conversationStatisticsRevisionProvider);
      final db = ref.watch(databaseProvider);
      final costRepo = ref.watch(costEventRepositoryProvider);
      final msgRepo = ref.watch(messageRepositoryProvider);
      final conv = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(conversationId))).getSingleOrNull();

      if (conv?.syncId != null && conv!.syncId!.isNotEmpty) {
        return costRepo.getConversationSearchCost(
          conv.syncId!,
          localConversationId: conversationId,
        );
      }

      return msgRepo.getConversationSearchCost(conversationId);
    });

/// Provider for suggestion chip prefill text.
/// ChatScreen sets this when a suggestion chip is tapped;
/// ChatInput consumes it to populate the text field.
final suggestionPrefillProvider =
    NotifierProvider<SuggestionPrefillNotifier, String>(
      SuggestionPrefillNotifier.new,
    );

/// Suggestion text waiting for the composer to consume it.
class SuggestionPrefillNotifier extends Notifier<String> {
  @override
  String build() => '';

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  String get state => super.state;

  @override
  set state(String value) => super.state = value;

  @override
  bool updateShouldNotify(String previous, String next) =>
      !identical(previous, next);
}

/// Text queued by artifact and other read-only surfaces for insertion into the
/// current draft. ChatInput consumes and clears it without replacing the draft.
final composerInsertProvider = NotifierProvider<ComposerInsertNotifier, String>(
  ComposerInsertNotifier.new,
);

/// Text waiting to be inserted into the current draft.
class ComposerInsertNotifier extends Notifier<String> {
  @override
  String build() => '';

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  String get state => super.state;

  @override
  set state(String value) => super.state = value;

  @override
  bool updateShouldNotify(String previous, String next) =>
      !identical(previous, next);
}

/// Provider for web search toggle state
/// When true, the next message will be sent with web search enabled
final webSearchEnabledProvider =
    NotifierProvider<WebSearchEnabledNotifier, bool>(
      WebSearchEnabledNotifier.new,
    );

/// Web-search toggle for the next message.
class WebSearchEnabledNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

/// The composer's send mode (P117): exactly one of Chat, Research, or
/// Agent. Replaces the two interacting booleans — illegal combinations
/// (research + agent) are now unrepresentable. Web search remains an
/// orthogonal toggle; Research implies it at send time.
/// Autonomy mode chosen in a brand-new chat's composer, before the chat has a
/// conversation record. The first agent send stores it as that chat's
/// per-chat override before the run starts, then clears it. Null means the
/// chat follows the Agent Mode default. Reset whenever a new chat opens.
final pendingAgentAutonomyProvider =
    NotifierProvider<PendingAgentAutonomyNotifier, AgentAutonomyMode?>(
      PendingAgentAutonomyNotifier.new,
    );

/// Autonomy override waiting for a new conversation.
class PendingAgentAutonomyNotifier extends Notifier<AgentAutonomyMode?> {
  @override
  AgentAutonomyMode? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  AgentAutonomyMode? get state => super.state;

  @override
  set state(AgentAutonomyMode? value) => super.state = value;

  @override
  bool updateShouldNotify(
    AgentAutonomyMode? previous,
    AgentAutonomyMode? next,
  ) => !identical(previous, next);
}

void normalizeHermesComposerState(ProviderContainer container) {
  container.read(webSearchEnabledProvider.notifier).state = false;
}

/// Runtime cache mapping assistant messageId → reasoning duration.
/// Populated by ChatScreen when a streaming session that contained
/// reasoning content completes successfully. Allows the Thoughts pill
/// to read "Thought for Xs" for the just-finished message. Not persisted
/// — clears on app restart.
final thinkingDurationCacheProvider =
    NotifierProvider<ThinkingDurationCacheNotifier, Map<int, Duration>>(
      ThinkingDurationCacheNotifier.new,
    );

/// Session cache of reasoning durations by assistant message ID.
class ThinkingDurationCacheNotifier extends Notifier<Map<int, Duration>> {
  @override
  Map<int, Duration> build() => <int, Duration>{};

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  Map<int, Duration> get state => super.state;

  @override
  set state(Map<int, Duration> value) => super.state = value;

  @override
  bool updateShouldNotify(
    Map<int, Duration> previous,
    Map<int, Duration> next,
  ) => !identical(previous, next);
}

/// SharedPreferences key for the user's display name (used in the empty-
/// state greeting). Stored separately from any sync identity so it works
/// for unsigned-in users too.
const String userDisplayNamePrefsKey = 'user_display_name';

/// Optional user display name shown in the empty-state greeting. Null when
/// unset — callers should render the greeting without the name span rather
/// than substitute a placeholder. Keeping it as a FutureProvider lets it
/// pick up settings changes without manual invalidation.
final userDisplayNameProvider = FutureProvider<String?>((ref) async {
  final identity = ref.watch(localDataIdentityProvider);
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs
      .getString(localDataPreferenceKey(identity, userDisplayNamePrefsKey))
      ?.trim();
  if (raw == null || raw.isEmpty) return null;
  return raw;
});

/// Stream provider for citations in a specific message
final messageCitationsProvider = StreamProvider.autoDispose
    .family<List<Citation>, int>((ref, messageId) {
      final repository = ref.watch(messageRepositoryProvider);
      return repository.watchCitations(messageId);
    });

/// Stream provider for search images in a specific message
final messageSearchImagesProvider = StreamProvider.autoDispose
    .family<List<SearchImage>, int>((ref, messageId) {
      final repository = ref.watch(messageRepositoryProvider);
      return repository.watchSearchImages(messageId);
    });

/// Data class for conversation statistics
class ConversationStats {
  final int messageCount;
  final int userMessages;
  final int assistantMessages;
  final int totalPromptTokens;
  final int totalCompletionTokens;
  final double totalCost;
  final bool webSearchUsed;
  final double searchCost;

  ConversationStats({
    required this.messageCount,
    required this.userMessages,
    required this.assistantMessages,
    required this.totalPromptTokens,
    required this.totalCompletionTokens,
    required this.totalCost,
    required this.webSearchUsed,
    required this.searchCost,
  });
}

/// Provider for conversation statistics
final conversationStatsProvider = FutureProvider.autoDispose
    .family<ConversationStats, int>((ref, conversationId) async {
      ref.watch(_conversationStatisticsRevisionProvider);
      final messageRepo = ref.watch(messageRepositoryProvider);
      final totalCostFuture = ref.watch(
        conversationCostProvider(conversationId).future,
      );
      final searchCostFuture = ref.watch(
        conversationSearchCostProvider(conversationId).future,
      );
      final messages = await messageRepo.getMessages(conversationId);
      final totalCost = await totalCostFuture;
      final searchCost = await searchCostFuture;

      int userMessages = 0;
      int assistantMessages = 0;
      int totalPromptTokens = 0;
      int totalCompletionTokens = 0;
      bool webSearchUsed = false;

      for (final message in messages) {
        if (message.role.name == 'user') {
          userMessages++;
        } else if (message.role.name == 'assistant') {
          assistantMessages++;
          totalPromptTokens += message.promptTokens ?? 0;
          totalCompletionTokens += message.completionTokens ?? 0;
          if (message.webSearchUsed) {
            webSearchUsed = true;
          }
        }
      }

      return ConversationStats(
        messageCount: messages.length,
        userMessages: userMessages,
        assistantMessages: assistantMessages,
        totalPromptTokens: totalPromptTokens,
        totalCompletionTokens: totalCompletionTokens,
        totalCost: totalCost,
        webSearchUsed: webSearchUsed,
        searchCost: searchCost,
      );
    });

/// Alias the active account's data-lane conversation repository.
final hermesNativeControlsRepositoryProvider =
    Provider<HermesConversationRepository?>((ref) {
      // Test doubles may not implement the conversation seam; never cast.
      final repository = ref.watch(hermesMessengerRepositoryProvider);
      return repository is HermesConversationRepository
          ? repository as HermesConversationRepository
          : null;
    });

typedef _TakeNativeStopAddress =
    Future<HermesConversationAddress?>? Function(
      HermesConversationRepository repository,
      int conversationId,
    );

final _nativeStopAddressRefreshKey = Object();
int _nextNativeStopAddressRefreshId = 0;

/// Start one bounded read and hand its future to the matching cache evaluation.
({int operationId, Future<HermesConversationAddress?> address})
refreshHermesNativeStopAddress(
  WidgetRef ref,
  HermesConversationRepository repository,
  int conversationId,
) {
  final operationId = ++_nextNativeStopAddressRefreshId;
  final address = _readHermesNativeAddress(
    repository,
    conversationId,
    operationId,
  );
  Future<HermesConversationAddress?>? handoff = address;
  Future<HermesConversationAddress?>? take(
    HermesConversationRepository candidate,
    int id,
  ) {
    if (id != conversationId || !identical(candidate, repository)) return null;
    final pending = handoff;
    handoff = null;
    return pending;
  }

  try {
    runZoned(
      () =>
          ref.refresh(hermesNativeConversationAddressProvider(conversationId)),
      zoneValues: {_nativeStopAddressRefreshKey: take},
    );
  } finally {
    // The handoff belongs to the synchronous refresh, even in child zones.
    handoff = null;
  }
  return (operationId: operationId, address: address);
}

/// Never guess an address from chat text or a physical transport channel.
final hermesNativeConversationAddressProvider = FutureProvider.autoDispose
    .family<HermesConversationAddress?, int>((ref, conversationId) {
      final repository = ref.watch(hermesNativeControlsRepositoryProvider);
      if (repository == null) return null;
      final take =
          Zone.current[_nativeStopAddressRefreshKey] as _TakeNativeStopAddress?;
      return take?.call(repository, conversationId) ??
          _readHermesNativeAddress(repository, conversationId);
    });

Future<HermesConversationAddress?> _readHermesNativeAddress(
  HermesConversationRepository repository,
  int conversationId, [
  int? operationId,
]) async {
  final fields = <String, LogValue>{
    if (operationId != null) ...{
      'operation': LogValue.token('native_stop_address_refresh'),
      'operationId': LogValue.count(operationId),
    },
  };
  final stopwatch = operationId == null ? null : (Stopwatch()..start());
  if (stopwatch != null) {
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      fields: fields,
    );
  }
  final result =
      await boundedOr<HermesConversationResult<HermesConversationAddress>?>(
        Future.sync(() => repository.loadConversationAddress(conversationId)),
        fallback: null,
        within: InteractionBudgets.storage,
        onFailure: LogEvents.uiActionFailed,
        fields: fields,
      );
  final address = result?.outcome == HermesConversationOutcome.accepted
      ? result?.value
      : null;
  // boundedOr already reported exceptions and timeouts with this ID.
  if (stopwatch != null && result != null) {
    AppLogger.instance.event(
      address == null
          ? LogEvents.uiHermesChatActionDegraded
          : LogEvents.uiHermesChatActionOk,
      fields: {
        ...fields,
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        if (address == null)
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSelectionUnavailable,
          ),
      },
    );
  }
  return address;
}
