// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// Key for drafts in the active local-data partition.
String _draftPrefix(LocalDataIdentity identity) =>
    localDataPreferenceKey(identity, 'draft_');

String _draftKey(LocalDataIdentity identity, String? conversationId) =>
    '${_draftPrefix(identity)}${conversationId ?? 'new'}';

/// Unsent chats share a slot only within the same project. Null preserves the
/// existing plain-new-chat preference key and its persisted drafts.
String? newChatDraftKey(int? projectId) =>
    projectId == null ? null : 'new_project_$projectId';

/// Provider for conversation drafts
///
/// Stores draft text per conversation with debounced persistence.
/// Use [newChatDraftKey] for new (unsaved) conversations.
class DraftNotifier extends Notifier<Map<String?, String>> {
  final Map<String?, Timer> _debounceTimers = {};
  static const _debounceMs = 500;
  late LocalDataIdentity _identity;
  Object? _buildToken;
  final Map<String?, int> _revisions = {};
  final Map<LocalDataIdentity, Future<void>> _partitionWrites = {};

  /// Sends in flight per account and slot. Not state: nothing redraws on it.
  final Map<(LocalDataIdentity, String?), int> _sending = {};

  @override
  Map<String?, String> build() {
    _cancelDebounces();
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _revisions.clear();
    _identity = identity;
    _buildToken = token;
    ref.onDispose(() {
      _cancelDebounces();
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _loadAllDrafts(identity, token);
    return {};
  }

  void _cancelDebounces() {
    for (final timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
  }

  Future<void> _loadAllDrafts(LocalDataIdentity identity, Object token) async {
    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    final prefix = _draftPrefix(identity);
    final keys = prefs.getKeys().where((key) => key.startsWith(prefix));
    final drafts = <String?, String>{};

    for (final key in keys) {
      final value = prefs.getString(key);
      if (value != null && value.isNotEmpty) {
        // Extract conversation ID from key
        final id = key.substring(prefix.length);
        drafts[id == 'new' ? null : id] = value;
      }
    }

    if (_identity != identity || !identical(_buildToken, token)) return;
    state = {
      for (final entry in drafts.entries)
        if (!_revisions.containsKey(entry.key)) entry.key: entry.value,
      ...state,
    };
  }

  /// Get draft for a conversation
  String getDraft(String? conversationId) {
    return state[conversationId] ?? '';
  }

  /// Update draft with debounced persistence
  void updateDraft(String? conversationId, String text) {
    // Update state immediately for responsive UI
    final revision = (_revisions[conversationId] ?? 0) + 1;
    _revisions[conversationId] = revision;
    state = {...state, conversationId: text};

    // Debounce persistence
    _debounceTimers.remove(conversationId)?.cancel();
    final identity = _identity;
    final token = _buildToken;
    late final Timer timer;
    timer = Timer(const Duration(milliseconds: _debounceMs), () {
      if (!identical(_debounceTimers[conversationId], timer)) return;
      _debounceTimers.remove(conversationId);
      runDetachedAction(
        event: LogEvents.settingsPersistFailed,
        within: InteractionBudgets.storage,
        fields: {'phase': LogValue.token('chat_draft_save')},
        action: () =>
            _persistDraft(identity, conversationId, text, revision, token),
      );
    });
    _debounceTimers[conversationId] = timer;
  }

  /// Captures the exact draft lifetime so acceptance can clear it after the
  /// composer is replaced, without touching another account or newer edit.
  ({bool Function() isCurrent, Future<void> Function() clear})
  captureSubmittedDraft(String? conversationId) {
    final token = _buildToken;
    final identity = _identity;
    final revision = _revisions[conversationId] ?? 0;
    bool isCurrent() =>
        token != null && identical(_buildToken, token) && _identity == identity;
    return (
      isCurrent: isCurrent,
      clear: () async {
        if (!isCurrent() || (_revisions[conversationId] ?? 0) != revision) {
          return;
        }
        await clearDraft(conversationId);
      },
    );
  }

  /// Marks a send of [conversationId]'s text as in flight until the returned
  /// callback runs; later calls do nothing. While it is marked, a composer of
  /// another target opened meanwhile does not carry the slot: the text stays
  /// with its sender.
  void Function() markSending(String? conversationId) {
    final send = (_identity, conversationId);
    _sending[send] = (_sending[send] ?? 0) + 1;
    var settled = false;
    return () {
      if (settled) return;
      settled = true;
      final left = _sending[send]! - 1;
      if (left == 0) {
        _sending.remove(send);
      } else {
        _sending[send] = left;
      }
    };
  }

  /// Whether a send of [conversationId]'s text is in flight in this account.
  bool isSending(String? conversationId) =>
      _sending.containsKey((_identity, conversationId));

  /// Clear draft (call after successful send).
  Future<void> clearDraft(String? conversationId) async {
    _debounceTimers.remove(conversationId)?.cancel();
    final revision = (_revisions[conversationId] ?? 0) + 1;
    _revisions[conversationId] = revision;
    final updated = Map<String?, String>.from(state)..remove(conversationId);
    state = updated;
    await _persistDraft(_identity, conversationId, '', revision, _buildToken);
  }

  /// Migrate draft from new conversation to saved conversation ID
  Future<void> migrateDraft(String newConversationId) async {
    final identity = _identity;
    final newConversationDraft = state[null];
    if (newConversationDraft != null && newConversationDraft.isNotEmpty) {
      _debounceTimers.remove(null)?.cancel();
      _debounceTimers.remove(newConversationId)?.cancel();
      // Move draft to new conversation ID
      final updated = Map<String?, String>.from(state);
      updated.remove(null);
      updated[newConversationId] = newConversationDraft;
      state = updated;

      final oldRevision = (_revisions[null] ?? 0) + 1;
      final newRevision = (_revisions[newConversationId] ?? 0) + 1;
      _revisions[null] = oldRevision;
      _revisions[newConversationId] = newRevision;
      final token = _buildToken;
      await _persistDraft(identity, null, '', oldRevision, token);
      await _persistDraft(
        identity,
        newConversationId,
        newConversationDraft,
        newRevision,
        token,
      );
    }
  }

  Future<void> _persistDraft(
    LocalDataIdentity identity,
    String? conversationId,
    String text,
    int revision,
    Object? token,
  ) async {
    final previous = _partitionWrites[identity] ?? Future<void>.value();
    final settled = Completer<void>();
    _partitionWrites[identity] = settled.future;
    await previous;
    try {
      // A queued debounce must not use a disposed Ref or resurrect a cleared
      // draft. Serial writes also order removal after an already-started save.
      if (token == null ||
          !identical(_buildToken, token) ||
          _identity != identity ||
          _revisions[conversationId] != revision) {
        return;
      }
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      if (!identical(_buildToken, token) ||
          _identity != identity ||
          _revisions[conversationId] != revision) {
        return;
      }
      final key = _draftKey(identity, conversationId);
      final persisted = text.isEmpty
          ? await prefs.remove(key)
          : await prefs.setString(key, text);
      if (!persisted) throw StateError('Draft persistence was not confirmed');
    } finally {
      if (identical(_partitionWrites[identity], settled.future)) {
        unawaited(_partitionWrites.remove(identity));
      }
      settled.complete();
    }
  }
}

/// Global draft provider
final draftProvider = NotifierProvider<DraftNotifier, Map<String?, String>>(
  DraftNotifier.new,
);

/// Convenience provider for getting draft for a specific conversation
final conversationDraftProvider = Provider.family<String, String?>((
  ref,
  conversationId,
) {
  final drafts = ref.watch(draftProvider);
  return drafts[conversationId] ?? '';
});
