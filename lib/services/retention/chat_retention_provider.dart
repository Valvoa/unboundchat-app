// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../../core/local_data/local_data_identity.dart';

/// Available retention periods for unused chats
enum ChatRetentionPeriod {
  twentyFourHours('24 hours', Duration(hours: 24)),
  sevenDays('7 days', Duration(days: 7)),
  thirtyDays('30 days', Duration(days: 30)),
  ninetyDays('90 days', Duration(days: 90)),
  oneYear('1 year', Duration(days: 365));

  final String displayName;
  final Duration duration;
  const ChatRetentionPeriod(this.displayName, this.duration);
}

/// Settings state for chat retention policy
class ChatRetentionSettings {
  final bool enabled;
  final ChatRetentionPeriod period;
  final bool excludeBookmarked;

  const ChatRetentionSettings({
    this.enabled = false,
    this.period = ChatRetentionPeriod.sevenDays,
    this.excludeBookmarked = true,
  });

  ChatRetentionSettings copyWith({
    bool? enabled,
    ChatRetentionPeriod? period,
    bool? excludeBookmarked,
  }) {
    return ChatRetentionSettings(
      enabled: enabled ?? this.enabled,
      period: period ?? this.period,
      excludeBookmarked: excludeBookmarked ?? this.excludeBookmarked,
    );
  }

  /// Calculate the cutoff date based on the retention period
  DateTime get cutoffDate => DateTime.now().subtract(period.duration);
}

/// A saved retention policy could not qualify this owner or storage effect.
final class ChatRetentionPolicyUnavailable implements Exception {
  /// Creates a content-free policy refusal.
  const ChatRetentionPolicyUnavailable();
  @override
  String toString() => 'Chat retention policy unavailable';
}

/// Immutable policy authority for exactly one partition and settings revision.
final class ChatRetentionPolicySnapshot {
  ChatRetentionPolicySnapshot._(this.identity, this.settings, this._isCurrent);

  /// The namespace that supplied this policy.
  final LocalDataIdentity identity;

  /// Acknowledged settings for this cleanup.
  final ChatRetentionSettings settings;
  final bool Function() _isCurrent;

  /// Safe after disposal, policy edits, and A → B → A partition replacement.
  bool get isCurrent => _isCurrent();

  /// Refuses an obsolete cleanup before its next destructive effect.
  void requireCurrent() {
    if (!isCurrent) throw const ChatRetentionPolicyUnavailable();
  }
}

/// Owns policy hydration and acknowledged writes in a captured partition.
class ChatRetentionSettingsNotifier extends Notifier<ChatRetentionSettings> {
  static const _policyKey = 'chat_retention_policy';
  static const _enabledKey = 'chat_retention_enabled';
  static const _periodKey = 'chat_retention_period';
  static const _excludeBookmarkedKey = 'chat_retention_exclude_bookmarked';
  static const _lastCleanupKey = 'chat_retention_last_cleanup';
  static const _lastSyncedAtKey = 'chat_retention_last_synced_at';
  late LocalDataIdentity _identity;
  late LocalDataWorkAdmissionBarrier _admission;
  late int _generation;
  Object? _buildToken;
  int _revision = 0;
  bool _resolved = false;
  bool _hasHydrated = false;
  bool _failed = false;
  late Future<ChatRetentionPolicySnapshot> _ready;
  Future<void> _writes = Future<void>.value();
  Completer<void> _changed = Completer<void>();

  /// Schedules sync only after an acknowledged user edit.
  void Function()? onSettingsChanged;

  @override
  ChatRetentionSettings build() {
    _identity = ref.watch(localDataIdentityProvider);
    _admission = ref.watch(localDataWorkAdmissionBarrierProvider);
    _generation = _admission.graphGeneration;
    final token = Object();
    _buildToken = token;
    _revision = 0;
    _resolved = false;
    _hasHydrated = false;
    _failed = false;
    _signalChanged();
    ref.onDispose(() {
      if (identical(_buildToken, token)) {
        _buildToken = null;
        _resolved = false;
        _signalChanged();
      }
    });
    _ready = _load(_identity, token, 0, _preferences(_identity));
    _observe(_ready);
    return const ChatRetentionSettings();
  }

  void _signalChanged() {
    final previous = _changed;
    _changed = Completer<void>();
    previous.complete();
  }

  bool _isCurrent(LocalDataIdentity identity, Object token, int revision) {
    if (_identity != identity ||
        !identical(_buildToken, token) ||
        _revision != revision) {
      return false;
    }
    try {
      _admission.requireGeneration(identity, _generation);
      return true;
      // log-hygiene: ignore waitForLoad/cleanup propagate the typed policy
      // refusal; _observe and existing startup/UI reporters report failure.
    } on LocalDataWorkAdmissionException {
      return false;
    }
  }

  void _requireCurrent(LocalDataIdentity identity, Object token, int revision) {
    if (!_isCurrent(identity, token, revision)) {
      throw const ChatRetentionPolicyUnavailable();
    }
  }

  Future<LocalDataPreferences> _preferences(LocalDataIdentity identity) =>
      ref.read(localDataPreferencesProvider(identity));

  ChatRetentionPolicySnapshot _snapshot(
    LocalDataIdentity identity,
    Object token,
    int revision,
    ChatRetentionSettings settings,
  ) => ChatRetentionPolicySnapshot._(
    identity,
    settings,
    () => _resolved && _isCurrent(identity, token, revision),
  );

  /// Waits for acknowledged settings; never interprets hydration as disabled.
  Future<ChatRetentionPolicySnapshot> waitForLoad() async {
    if (_buildToken == null) throw const ChatRetentionPolicyUnavailable();
    final result = await Future.any<ChatRetentionPolicySnapshot>([
      _ready,
      _changed.future.then((_) => throw const ChatRetentionPolicyUnavailable()),
    ]);
    result.requireCurrent();
    return result;
  }

  Future<ChatRetentionPolicySnapshot> _load(
    LocalDataIdentity identity,
    Object token,
    int revision,
    Future<LocalDataPreferences> preferences, {
    bool reload = false,
  }) async {
    AppLogger.instance.event(
      LogEvents.storageChatRetentionStarted,
      fields: {'phase': LogValue.token('load')},
    );
    final prefs = await preferences;
    _requireCurrent(identity, token, revision);
    if (reload) {
      await prefs.reload();
      _requireCurrent(identity, token, revision);
    }
    final record = prefs.getString(_policyKey);
    final ChatRetentionSettings loaded;
    if (record != null) {
      loaded = _decodePolicy(record);
    } else {
      // Missing bookmark protection has always defaulted to true. Enabled
      // and period must both be valid to retain legacy deletion authority.
      final enabled = prefs.get(_enabledKey);
      final index = prefs.get(_periodKey);
      final exclude = prefs.get(_excludeBookmarkedKey);
      final validPeriod =
          index is int &&
          index >= 0 &&
          index < ChatRetentionPeriod.values.length;
      final validLegacy =
          enabled is bool &&
          validPeriod &&
          (exclude == null || exclude is bool);
      final hasLegacy = enabled != null || index != null || exclude != null;
      loaded = ChatRetentionSettings(
        enabled: validLegacy && enabled == true,
        period: validPeriod
            ? ChatRetentionPeriod.values[index]
            : ChatRetentionPeriod.sevenDays,
        excludeBookmarked: exclude is bool ? exclude : true,
      );
      await _ownedMutation(identity, token, revision, () async {
        await _writePolicy(prefs, loaded);
      });
      _requireCurrent(identity, token, revision);
      if (hasLegacy && !validLegacy) {
        AppLogger.instance.event(
          LogEvents.storagePolicyMutationDegraded,
          fields: {
            'phase': LogValue.token('migration'),
            'reason': LogValue.token('legacy_retention_incomplete_or_invalid'),
          },
        );
      }
    }
    _logPolicy(loaded, record == null ? 'migration' : 'load');
    _resolved = true;
    _hasHydrated = true;
    _failed = false;
    state = loaded;
    return _snapshot(identity, token, revision, loaded);
  }

  String _encodePolicy(ChatRetentionSettings settings) => jsonEncode({
    'version': 1,
    'enabled': settings.enabled,
    'periodIndex': settings.period.index,
    'excludeBookmarked': settings.excludeBookmarked,
  });

  ChatRetentionSettings _decodePolicy(String record) {
    final value = jsonDecode(record);
    if (value is! Map<String, dynamic> ||
        value['version'] != 1 ||
        value['enabled'] is! bool ||
        value['excludeBookmarked'] is! bool ||
        value['periodIndex'] is! int) {
      throw const ChatRetentionPolicyUnavailable();
    }
    final index = value['periodIndex'] as int;
    if (index < 0 || index >= ChatRetentionPeriod.values.length) {
      throw const ChatRetentionPolicyUnavailable();
    }
    return ChatRetentionSettings(
      enabled: value['enabled'] as bool,
      period: ChatRetentionPeriod.values[index],
      excludeBookmarked: value['excludeBookmarked'] as bool,
    );
  }

  Future<void> _writePolicy(
    LocalDataPreferences prefs,
    ChatRetentionSettings settings,
  ) async {
    final record = _encodePolicy(settings);
    if (!await prefs.setString(_policyKey, record)) {
      throw const ChatRetentionPolicyUnavailable();
    }
    await prefs.reload();
    if (prefs.getString(_policyKey) != record) {
      throw const ChatRetentionPolicyUnavailable();
    }
  }

  void _logPolicy(ChatRetentionSettings settings, String phase) {
    AppLogger.instance.event(
      LogEvents.storageChatRetentionOk,
      fields: {
        'phase': LogValue.token(phase),
        'enabled': LogValue.flag(settings.enabled),
        'period': LogValue.name(settings.period),
        'excludeBookmarked': LogValue.flag(settings.excludeBookmarked),
      },
    );
  }

  void _observe(Future<ChatRetentionPolicySnapshot> pending) {
    unawaited(
      pending.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          if (identical(_ready, pending)) _failed = true;
          AppLogger.instance.event(
            LogEvents.storageChatRetentionFailed,
            fields: asyncFailureFields(
              error,
              source: 'chat_retention_provider',
              operation: 'load_or_save',
              category: 'storage',
            ),
          );
        },
      ),
    );
  }

  Future<T> _ownedMutation<T>(
    LocalDataIdentity identity,
    Object token,
    int revision,
    Future<T> Function() action,
  ) async {
    _requireCurrent(identity, token, revision);
    final settled = Completer<void>();
    final lease = _admission.acquire(identity);
    late final void Function() remove;
    try {
      remove = _admission.addCloseHook(() => settled.future);
    } finally {
      lease.release();
    }
    try {
      return await action();
    } finally {
      settled.complete();
      remove();
    }
  }

  Future<void> _save(ChatRetentionSettings next, {required bool localEdit}) {
    final token = _buildToken;
    if (token == null) {
      return Future.error(const ChatRetentionPolicyUnavailable());
    }
    AppLogger.instance.event(
      LogEvents.storageChatRetentionStarted,
      fields: {'phase': LogValue.token('save')},
    );
    final identity = _identity;
    final revision = ++_revision;
    _resolved = false;
    _failed = false;
    _signalChanged();
    state = next;
    final preferences = _preferences(identity);
    final previous = _writes;
    final pending = _ownedMutation(identity, token, revision, () async {
      await previous;
      _requireCurrent(identity, token, revision);
      final prefs = await preferences;
      _requireCurrent(identity, token, revision);
      final record = _encodePolicy(next);
      if (!await prefs.setString(_policyKey, record)) {
        throw const ChatRetentionPolicyUnavailable();
      }
      _requireCurrent(identity, token, revision);
      if (localEdit &&
          !await prefs.setString(
            _lastSyncedAtKey,
            DateTime.now().toUtc().toIso8601String(),
          )) {
        throw const ChatRetentionPolicyUnavailable();
      }
      await prefs.reload();
      _requireCurrent(identity, token, revision);
      if (prefs.getString(_policyKey) != record) {
        throw const ChatRetentionPolicyUnavailable();
      }
      _logPolicy(next, 'save');
      _resolved = true;
      state = next;
      if (localEdit) onSettingsChanged?.call();
      return _snapshot(identity, token, revision, next);
    });
    _ready = pending;
    _observe(pending);
    _writes = pending.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.storagePolicyMutationTimedOut
              : LogEvents.storagePolicyMutationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'chat_retention_provider',
            operation: 'save',
            category: 'storage',
          ),
        );
      },
    );
    return pending.then<void>((_) {});
  }

  Future<ChatRetentionSettings> _editableSettings() async {
    final token = _buildToken;
    if (token == null) throw const ChatRetentionPolicyUnavailable();
    final identity = _identity;
    final revision = _revision;
    _requireCurrent(identity, token, revision);
    if (_failed && _hasHydrated) {
      // A failed write leaves a complete proposed choice, but no cleanup/sync
      // authority. An explicit retry rewrites every field and proves readback.
      await _writes;
      _requireCurrent(identity, token, revision);
      return state;
    }
    if (_failed) {
      // Only an explicit edit retries failed hydration; cleanup never guesses.
      // A failed cached provider Future must not strand all later retries.
      ref.invalidate(localDataSharedPreferencesProvider(identity));
      ref.invalidate(localDataPreferencesProvider(identity));
      _failed = false;
      _ready = _load(
        identity,
        token,
        revision,
        _preferences(identity),
        reload: true,
      );
      _observe(_ready);
    }
    final policy = await waitForLoad();
    policy.requireCurrent();
    return policy.settings;
  }

  Future<void> _edit(
    ChatRetentionSettings Function(ChatRetentionSettings) change,
  ) async {
    final token = _buildToken;
    if (token == null) throw const ChatRetentionPolicyUnavailable();
    final identity = _identity;
    final revision = _revision;
    final base = await _editableSettings();
    _requireCurrent(identity, token, revision);
    await _save(change(base), localEdit: true);
  }

  /// Saves a user choice without replacing the other still-loading fields.
  Future<void> setEnabled(bool enabled) =>
      _edit((base) => base.copyWith(enabled: enabled));

  /// Saves a user-selected retention period after policy hydration.
  Future<void> setPeriod(ChatRetentionPeriod period) =>
      _edit((base) => base.copyWith(period: period));

  /// Saves bookmark protection after policy hydration.
  Future<void> setExcludeBookmarked(bool exclude) =>
      _edit((base) => base.copyWith(excludeBookmarked: exclude));

  /// Reads the captured namespace's last completed cleanup.
  static Future<DateTime?> getLastCleanup(LocalDataIdentity identity) async {
    final prefs = await LocalDataPreferences.getInstance(identity);
    final timestamp = prefs.getInt(_lastCleanupKey);
    return timestamp == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(timestamp);
  }

  /// Records cleanup only while its exact original policy remains current.
  Future<void> recordCleanup(
    ChatRetentionPolicySnapshot policy,
    DateTime time,
  ) async {
    policy.requireCurrent();
    final token = _buildToken!;
    final revision = _revision;
    await _ownedMutation(policy.identity, token, revision, () async {
      final prefs = await _preferences(policy.identity);
      policy.requireCurrent();
      if (!await prefs.setInt(_lastCleanupKey, time.millisecondsSinceEpoch)) {
        throw const ChatRetentionPolicyUnavailable();
      }
      await prefs.reload();
      policy.requireCurrent();
      if (prefs.getInt(_lastCleanupKey) != time.millisecondsSinceEpoch) {
        throw const ChatRetentionPolicyUnavailable();
      }
    });
  }

  /// Reads hydrated metadata for the current sync reconciliation.
  Future<DateTime?> getLastSyncedAt() async {
    final policy = await waitForLoad();
    final prefs = await _preferences(policy.identity);
    policy.requireCurrent();
    return DateTime.tryParse(prefs.getString(_lastSyncedAtKey) ?? '');
  }

  /// Writes the acknowledged sync timestamp in the original policy namespace.
  Future<void> setLastSyncedAt(DateTime timestamp) async {
    final policy = await waitForLoad();
    final token = _buildToken!;
    final revision = _revision;
    await _ownedMutation(policy.identity, token, revision, () async {
      final prefs = await _preferences(policy.identity);
      policy.requireCurrent();
      final value = timestamp.toUtc().toIso8601String();
      if (!await prefs.setString(_lastSyncedAtKey, value)) {
        throw const ChatRetentionPolicyUnavailable();
      }
      await prefs.reload();
      policy.requireCurrent();
      if (prefs.getString(_lastSyncedAtKey) != value) {
        throw const ChatRetentionPolicyUnavailable();
      }
    });
  }

  /// Exports qualified policy, never an unresolved disabled placeholder.
  Map<String, dynamic> toJson() {
    final token = _buildToken;
    if (token == null || !_resolved) {
      throw const ChatRetentionPolicyUnavailable();
    }
    _requireCurrent(_identity, token, _revision);
    return {
      'enabled': state.enabled,
      'periodIndex': state.period.index,
      'excludeBookmarked': state.excludeBookmarked,
    };
  }

  /// Applies synced settings with the same ownership and backing-store proof.
  Future<void> fromJson(Map<String, dynamic> json) async {
    final policy = await waitForLoad();
    policy.requireCurrent();
    final index = json['periodIndex'] as int? ?? 1;
    await _save(
      ChatRetentionSettings(
        enabled: json['enabled'] as bool? ?? false,
        period: ChatRetentionPeriod
            .values[index.clamp(0, ChatRetentionPeriod.values.length - 1)],
        excludeBookmarked: json['excludeBookmarked'] as bool? ?? true,
      ),
      localEdit: false,
    );
  }
}

/// Captured, hydrated retention policy and its acknowledged mutation owner.
final chatRetentionSettingsProvider =
    NotifierProvider<ChatRetentionSettingsNotifier, ChatRetentionSettings>(
      ChatRetentionSettingsNotifier.new,
    );
