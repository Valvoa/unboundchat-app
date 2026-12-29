// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../hermes/hermes_conversation_previews.dart';
import '../../domain/conversation_activity.dart';
import '../../domain/conversation_list_item.dart';
import 'chat_providers.dart';
import 'conversation_port_bindings.dart';
import 'conversation_activity_providers.dart';
import 'conversation_unread_providers.dart';

/// A timeout or uncertain acknowledgement must retain the pending mutation.
enum ConversationMutationOutcome { confirmed, pending, rejected, unknown }

/// Bind this to the data lane's account/partition-scoped implementation.
///
/// Writes must recheck admission, persist pending work before transport, and
/// publish a tombstone only after confirmation. Archive is device-local.
abstract interface class ConversationListPort {
  Stream<List<ConversationListItem>> watchItems();
  Future<ConversationMutationOutcome> setArchived(int id, bool archived);
  Future<ConversationMutationOutcome> rename(int id, String title);
  Future<ConversationMutationOutcome> delete(int id);
}

/// Optional visible feed. Bookkeeping always uses [ConversationListPort.watchItems].
abstract interface class VisibleConversationListPort {
  Stream<List<ConversationListItem>> watchVisibleItems();
}

/// Optional persisted state feed; fakes and local-only ports may omit it.
abstract interface class ConversationMutationStatePort {
  Stream<ConversationMutationOutcome?> watchMutation(int id);
}

/// Optional admission detail for the most recent explicit deletion attempt.
/// The outcome stays rejected; callers can explain a known local refusal.
abstract interface class ConversationDeleteFailurePort {
  String? deleteFailureReason(int id);
}

/// Optional narrow deletion feed so a transcript never starts the whole list.
abstract interface class ConversationDeleteStatePort {
  Stream<bool> watchDeletePending(int id);
}

final _deletePendingProvider = StreamProvider.autoDispose.family<bool, int>((
  ref,
  id,
) {
  final port = ref.watch(conversationListPortProvider);
  return port is ConversationDeleteStatePort
      ? (port as ConversationDeleteStatePort).watchDeletePending(id)
      : Stream.value(false);
});

final conversationListMutationOutcomeProvider = StreamProvider.autoDispose
    .family<ConversationMutationOutcome?, int>((ref, id) {
      final port = ref.watch(conversationListPortProvider);
      return port is ConversationMutationStatePort
          ? (port as ConversationMutationStatePort).watchMutation(id)
          : Stream.value(null);
    });

/// Production uses the account-scoped data adapter. Null is a read-only test seam.
final conversationListPortProvider = Provider<ConversationListPort?>((ref) {
  ref.watch(localDataIdentityProvider);
  ref.watch(localDataPartitionAccessProvider);
  return BoundConversationListPort(ref);
});

final _portItemsProvider =
    StreamProvider.autoDispose<List<ConversationListItem>>(
      (ref) =>
          ref.watch(conversationListPortProvider)?.watchItems() ??
          const Stream.empty(),
    );

final _visiblePortItemsProvider =
    StreamProvider.autoDispose<List<ConversationListItem>>((ref) {
      final port = ref.watch(conversationListPortProvider);
      return port is VisibleConversationListPort
          ? (port as VisibleConversationListPort).watchVisibleItems()
          : const Stream.empty();
    });

/// Explicit visible feed for lists, counts and search archive labels.
/// Snapshot-only/legacy ports retain their existing presentation seam.
final visibleConversationListViewProvider =
    Provider.autoDispose<AsyncValue<List<ConversationListItem>>>((ref) {
      if (ref.watch(conversationListPortProvider)
          is! VisibleConversationListPort) {
        return ref.watch(conversationListViewProvider);
      }
      return _normalizeListResult(ref.watch(_visiblePortItemsProvider));
    });

/// A bounded, content-free reason for a whole-list failure. Release builds
/// obfuscate most error types, so the reason carries what the type cannot:
/// our own code-like `StateError` messages, SQLite result codes, or a kind.
String conversationListFailureReason(Object error) {
  final text = error.toString();
  final sqlite = RegExp(r'SqliteException\((\d+)\)').firstMatch(text);
  if (sqlite != null) return 'sqlite_${sqlite.group(1)}';
  if (error is StateError &&
      RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(error.message)) {
    return error.message;
  }
  if (error is FormatException) return 'format';
  if (error is TypeError) return 'type';
  return 'other';
}

AsyncValue<List<ConversationListItem>> _normalizeListResult(
  AsyncValue<List<ConversationListItem>> value,
) {
  final result = value.whenData(normalizeConversationList);
  if (result case AsyncError(:final error)) {
    AppLogger.instance.event(
      LogEvents.chatConversationListLoadFailed,
      fields: {
        'errorCode': LogValue.errorCode(
          AppErrorCode.conversationListLoadFailed,
        ),
        'reason': LogValue.token(conversationListFailureReason(error)),
      },
      error: error,
    );
  }
  return result;
}

final conversationListViewProvider =
    Provider.autoDispose<AsyncValue<List<ConversationListItem>>>((ref) {
      if (ref.watch(conversationListPortProvider) != null) {
        return _normalizeListResult(ref.watch(_portItemsProvider));
      }
      return ref.watch(conversationsProvider).whenData((conversations) {
        final hasNative = conversations.any(
          (c) => c.kind == ConversationKind.local,
        );
        final hasHermes = conversations.any(
          (c) => c.kind == ConversationKind.hermesRelay,
        );
        final activity = hasNative
            ? ref.watch(localConversationActivityProvider).value
            : null;
        final previews = hasHermes
            ? ref.watch(hermesConversationPreviewsProvider).value
            : null;
        final nativeUnread = hasNative
            ? ref.watch(unseenLocalConversationIdsProvider).value
            : null;
        final hermesUnread = hasHermes
            ? ref.watch(unseenHermesConversationIdsProvider).value
            : null;
        // This legacy store already orders by last message. Until activity
        // loads, metadata updatedAt must never become a new sorting clock.
        return List<ConversationListItem>.unmodifiable([
          for (final c in conversations)
            ConversationListItem(
              localConversationId: c.id,
              kind: c.kind,
              title: c.title,
              engineLabel: c.kind == ConversationKind.local
                  ? c.modelId ?? ''
                  : '',
              activityAt: ConversationActivity.of(
                c,
                localActivity: activity?[c.id],
              ),
              createdAt: c.createdAt,
              preview: c.kind == ConversationKind.hermesRelay
                  ? (previews?[c.id])
                  : ref.watch(lastMessagePreviewProvider(c.id)).value,
              unread:
                  (c.kind == ConversationKind.local
                          ? nativeUnread
                          : hermesUnread)
                      ?.contains(c.id) ??
                  false,
              archived: false,
              availability: c.kind == ConversationKind.local
                  ? ConversationListAvailability.available
                  : ConversationListAvailability.unknown,
              origin: null,
              pendingMutation: null,
            ),
        ]);
      });
    });

/// The saved engine label and state for headers without a second query.
final conversationListItemProvider = Provider.autoDispose
    .family<ConversationListItem?, int>((ref, id) {
      final items = ref.watch(conversationListViewProvider).value;
      for (final item in items ?? const <ConversationListItem>[]) {
        if (item.localConversationId == id) return item;
      }
      return null;
    });

/// Keeps one row per local identity and the store's activity/descending-ID order.
List<ConversationListItem> normalizeConversationList(
  List<ConversationListItem> items,
) {
  final unique = <int, ConversationListItem>{};
  for (final item in items) {
    final previous = unique[item.localConversationId];
    if (previous == null || !item.activityAt.isBefore(previous.activityAt)) {
      unique[item.localConversationId] = item;
    }
  }
  return unique.values.toList()..sort((a, b) {
    final activity = b.activityAt.compareTo(a.activityAt);
    return activity != 0
        ? activity
        : b.localConversationId.compareTo(a.localConversationId);
  });
}

/// Search uses the full projection; only list views apply archive visibility.
List<ConversationListItem> visibleConversationItems(
  List<ConversationListItem> items, {
  bool archived = false,
}) => items.where((item) => item.archived == archived).toList();

/// Pre-write and settlement phases shared by classic and projected deletion.
enum ConversationDeletePhase { waitingForAdmission, submitting }

final conversationDeletePhasesProvider =
    NotifierProvider<
      ConversationDeletePhases,
      Map<int, ConversationDeletePhase>
    >(ConversationDeletePhases.new);

class ConversationDeletePhases
    extends Notifier<Map<int, ConversationDeletePhase>> {
  @override
  Map<int, ConversationDeletePhase> build() {
    ref.watch(localDataIdentityProvider);
    return const {};
  }

  void set(int id, ConversationDeletePhase? phase) {
    if (state[id] == phase) return;
    if (phase == null) {
      state = {...state}..remove(id);
    } else {
      state = {...state, id: phase};
    }
  }
}

/// Includes UI admission while a write is entering the durable data owner.
final conversationListBusyProvider =
    NotifierProvider.autoDispose<
      ConversationListBusy,
      Map<int, ConversationListPendingMutation>
    >(ConversationListBusy.new);

/// Only a confirmed result or hard rejection releases this local send fence.
class ConversationListBusy
    extends Notifier<Map<int, ConversationListPendingMutation>> {
  final _leases = <int, Object>{};
  ProviderSubscription<AsyncValue<List<ConversationListItem>>>?
  _listSubscription;

  @override
  Map<int, ConversationListPendingMutation> build() {
    ref.watch(localDataIdentityProvider);
    ref.watch(conversationListPortProvider);
    _leases.clear();
    _listSubscription = null;
    return {};
  }

  Object? begin(int id, ConversationListPendingMutation mutation) {
    if (state.containsKey(id)) return null;
    final lease = Object();
    _leases[id] = lease;
    state = {...state, id: mutation};
    _listSubscription ??= ref.listen(conversationListViewProvider, (_, next) {
      final items = next.asData?.value;
      if (items == null) return;
      // Once durable pending state is visible, the data owner keeps the
      // fence and can later release it on rejection or a tombstone.
      final handedOff = <int>{
        for (final item in items)
          if (item.pendingMutation != null &&
              state[item.localConversationId] == item.pendingMutation)
            item.localConversationId,
      };
      if (handedOff.isEmpty) return;
      for (final id in handedOff) {
        _leases.remove(id);
      }
      state = {...state}..removeWhere((id, _) => handedOff.contains(id));
      if (_leases.isEmpty) {
        _listSubscription?.close();
        _listSubscription = null;
      }
    });
    return lease;
  }

  void settle(int id, ConversationMutationOutcome outcome, Object lease) {
    if (!ref.mounted || !identical(_leases[id], lease)) return;
    if (outcome == ConversationMutationOutcome.confirmed ||
        outcome == ConversationMutationOutcome.rejected) {
      _leases.remove(id);
      state = {...state}..remove(id);
      if (_leases.isEmpty) {
        _listSubscription?.close();
        _listSubscription = null;
      }
    }
  }
}

/// Shared send-admission input for the orchestrator's composer/sender wiring.
final conversationListSendBlockedProvider = Provider.autoDispose
    .family<bool, int>((ref, id) {
      if (ref.watch(
                conversationDeletePhasesProvider.select((phases) => phases[id]),
              ) !=
              null ||
          ref.watch(conversationListBusyProvider)[id] ==
              ConversationListPendingMutation.delete) {
        return true;
      }
      if (ref.watch(conversationListPortProvider)
          is ConversationDeleteStatePort) {
        return ref.watch(_deletePendingProvider(id)).value ?? false;
      }
      return ref
              .watch(conversationListViewProvider)
              .value
              ?.any(
                (item) =>
                    item.localConversationId == id &&
                    item.pendingMutation ==
                        ConversationListPendingMutation.delete,
              ) ??
          false;
    });
