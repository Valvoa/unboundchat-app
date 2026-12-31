// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'ai_transfer_client_admission.dart';
import '../subscription/subscription_providers.dart';

/// Whether the persisted policy can authorize a request.
enum PrivacyPolicyResolution { unresolved, resolved, failed }

/// Content-free classifications for policy admission and saving failures.
enum PrivacyPolicyUnavailableReason {
  loadFailed,
  persistenceFailed,
  contextChanged,
}

/// A known refusal before content handoff, with no storage detail or content.
final class PrivacyPolicyUnavailableException implements Exception {
  /// Creates a known unsent refusal or visible saving failure.
  const PrivacyPolicyUnavailableException(this.reason);

  /// The failure category; no original storage payload is retained.
  final PrivacyPolicyUnavailableReason reason;

  @override
  String toString() => 'PrivacyPolicyUnavailableException(${reason.name})';
}

/// Saved policy and the exact graph/edit which authorized reading it.
/// Currentness remains safe to query after its provider is disposed.
final class PrivacyPolicySnapshot {
  const PrivacyPolicySnapshot._(
    this.identity,
    this.zdrEnabled,
    this._isCurrent,
  );

  /// Exact partition which owns the saved preference.
  final LocalDataIdentity identity;

  /// Saved choice, independent of subscription status.
  final bool zdrEnabled;
  final bool Function() _isCurrent;

  /// Whether this graph, partition, and settings revision remain authoritative.
  bool get isCurrent => _isCurrent();
}

/// Immutable request policy for the exact saved choice and owner.
/// Every actual request carries [isCurrent] to its final transport handoff.
typedef PrivacyPolicySource =
    Future<PrivacyPolicyRequest> Function(LocalDataIdentity identity);

/// One request's immutable saved preference and owner authority.
final class PrivacyPolicyRequest {
  const PrivacyPolicyRequest._(this.identity, this.zdrEnabled, this._isCurrent);

  /// Namespace whose immutable saved preference authorizes this request.
  final LocalDataIdentity identity;

  /// Whether this request must use zero-data-retention routing.
  final bool zdrEnabled;
  final bool Function() _isCurrent;

  /// Safe after caller or policy disposal; false always refuses unsent content.
  bool get isCurrent => _isCurrent();

  /// Refuses a stale request before service lookup or paid dispatch can proceed.
  void requireCurrent() {
    if (!isCurrent) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
  }

  /// Refuses saved retention intent when the actual recipient cannot honor it.
  void requireRecipient({required bool zeroRetentionQualified}) {
    requireCurrent();
    if (zdrEnabled && !zeroRetentionQualified) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.retentionUnavailable,
      );
    }
  }
}

/// Waits for durable policy and captures the caller and saved privacy choice.
/// [ownerIsCurrent] must be safe after disposal and must guard any Ref reads.
/// [readProDecision] is retained for caller compatibility and is never read:
/// subscription changes cannot weaken or block a saved privacy choice.
Future<PrivacyPolicyRequest> waitForPrivacyPolicy({
  required PrivacySettingsNotifier settings,
  required EntitlementDecision Function() readProDecision,
  required bool Function() ownerIsCurrent,
}) async {
  try {
    final snapshot = await settings.waitForLoad();
    if (!ownerIsCurrent() || !snapshot.isCurrent) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    final request = PrivacyPolicyRequest._(
      snapshot.identity,
      snapshot.zdrEnabled,
      () => ownerIsCurrent() && snapshot.isCurrent,
    );
    request.requireCurrent();
    return request;
  } on AiTransferAdmissionException {
    rethrow;
  } on PrivacyPolicyUnavailableException {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.contextChanged,
    );
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.uiPrivacySettingBlocked,
      fields: {
        'setting': LogValue.token('zero_data_retention'),
        'reason': LogValue.token('request_authority_failed'),
        'failureType': LogValue.errorType(error),
      },
    );
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.contextChanged,
    );
  }
}

/// Privacy UI state. Unresolved and failed values are never request authority.
class PrivacySettings {
  /// Builds UI state without supplying request authority.
  const PrivacySettings({
    this.zdrEnabled = false,
    this.resolution = PrivacyPolicyResolution.unresolved,
    this.failure,
    this.pendingZdrEnabled,
  });

  /// The last saved or currently proposed choice displayed by the UI.
  final bool zdrEnabled;

  /// Explicit readiness of that choice.
  final PrivacyPolicyResolution resolution;

  /// The visible unavailable-policy reason, when loading or saving failed.
  final PrivacyPolicyUnavailableReason? failure;

  /// Exact explicit edit available for retry after a failed save. A failed
  /// initial load never supplies a proposed privacy choice.
  final bool? pendingZdrEnabled;

  /// Whether a successfully loaded or saved policy is available.
  bool get isResolved => resolution == PrivacyPolicyResolution.resolved;

  /// Copies the display choice while preserving its readiness.
  PrivacySettings copyWith({bool? zdrEnabled}) => PrivacySettings(
    zdrEnabled: zdrEnabled ?? this.zdrEnabled,
    resolution: resolution,
    failure: failure,
    pendingZdrEnabled: pendingZdrEnabled,
  );
}

/// Loads and saves policy under exact graph and edit ownership.
class PrivacySettingsNotifier extends Notifier<PrivacySettings> {
  static const _zdrEnabledKey = 'privacy_zdr_enabled';
  late LocalDataIdentity _identity;
  late LocalDataWorkAdmissionBarrier _admission;
  int _graphGeneration = 0;
  Object? _buildToken;
  int _editRevision = 0;
  bool _resolved = false;
  Completer<void> _authorityChanged = Completer<void>();
  late Future<PrivacyPolicySnapshot> _ready;
  Future<void> _writes = Future<void>.value();

  @override
  PrivacySettings build() {
    _signalAuthorityChanged();
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _buildToken = token;
    _editRevision = 0;
    _resolved = false;
    _admission = ref.read(localDataWorkAdmissionBarrierProvider);
    _graphGeneration = _admission.graphGeneration;
    ref.onDispose(() {
      if (identical(_buildToken, token)) {
        _buildToken = null;
        _resolved = false;
        _signalAuthorityChanged();
      }
    });
    final preferences = ref.read(localDataPreferencesProvider(identity));
    _ready = _loadSettings(identity, token, 0, preferences);
    _observe(_ready);
    return const PrivacySettings();
  }

  void _signalAuthorityChanged() {
    final previous = _authorityChanged;
    _authorityChanged = Completer<void>();
    previous.complete();
  }

  bool _owns(LocalDataIdentity identity, Object token, int revision) =>
      identical(_buildToken, token) &&
      _identity == identity &&
      _editRevision == revision;

  bool _graphIsCurrent() {
    try {
      _admission.requireGeneration(_identity, _graphGeneration);
      return true;
      // log-hygiene: ignore This typed refusal becomes isCurrent=false; waitForLoad
      // reports contextChanged and request admission rejects before handoff.
    } on LocalDataWorkAdmissionException {
      return false;
    }
  }

  void _requireCurrent(LocalDataIdentity identity, Object token, int revision) {
    if (!_owns(identity, token, revision) || !_graphIsCurrent()) {
      throw const PrivacyPolicyUnavailableException(
        PrivacyPolicyUnavailableReason.contextChanged,
      );
    }
  }

  PrivacyPolicySnapshot _snapshot(
    LocalDataIdentity identity,
    Object token,
    int revision,
    bool enabled,
  ) => PrivacyPolicySnapshot._(
    identity,
    enabled,
    () => _resolved && _owns(identity, token, revision) && _graphIsCurrent(),
  );

  /// Content callers must await this and recheck [PrivacyPolicySnapshot.isCurrent]
  /// immediately before handoff.
  Future<PrivacyPolicySnapshot> waitForLoad() async {
    // A closed graph refuses at once, so its cutover never waits for a caller
    // which is itself waiting for the cutover.
    if (_buildToken == null || !_graphIsCurrent()) {
      throw const PrivacyPolicyUnavailableException(
        PrivacyPolicyUnavailableReason.contextChanged,
      );
    }
    final policy = await Future.any<PrivacyPolicySnapshot>([
      _ready,
      _authorityChanged.future.then((_) {
        throw const PrivacyPolicyUnavailableException(
          PrivacyPolicyUnavailableReason.contextChanged,
        );
      }),
    ]);
    if (!policy.isCurrent) {
      throw const PrivacyPolicyUnavailableException(
        PrivacyPolicyUnavailableReason.contextChanged,
      );
    }
    return policy;
  }

  Future<PrivacyPolicySnapshot> _loadSettings(
    LocalDataIdentity identity,
    Object token,
    int revision,
    Future<LocalDataPreferences> preferences,
  ) async {
    final retired = _authorityChanged.future;
    try {
      final prefs = await preferences;
      // An account cutover rebuilds this graph before it opens. Failing here
      // would leave every request refused until the app restarts. A failed
      // cutover never opens it, so the wait also ends with this build.
      await Future.any([_admission.waitForOpen(_graphGeneration), retired]);
      _requireCurrent(identity, token, revision);
      final enabled = prefs.getBool(_zdrEnabledKey) ?? prefs.settingsLost;
      _resolved = true;
      state = PrivacySettings(
        zdrEnabled: enabled,
        resolution: PrivacyPolicyResolution.resolved,
      );
      AppLogger.instance.event(
        LogEvents.uiPrivacySettingsObserved,
        fields: {
          'setting': LogValue.token('zero_data_retention'),
          'enabled': LogValue.flag(enabled),
          'source': LogValue.token('load'),
        },
      );
      return _snapshot(identity, token, revision, enabled);
    } catch (error) {
      final reason = error is PrivacyPolicyUnavailableException
          ? error.reason
          : PrivacyPolicyUnavailableReason.loadFailed;
      _failIfOwned(identity, token, revision, reason);
      throw PrivacyPolicyUnavailableException(reason);
    }
  }

  void _failIfOwned(
    LocalDataIdentity identity,
    Object token,
    int revision,
    PrivacyPolicyUnavailableReason reason,
  ) {
    if (!_owns(identity, token, revision)) return;
    _resolved = false;
    state = PrivacySettings(
      zdrEnabled: state.zdrEnabled,
      resolution: PrivacyPolicyResolution.failed,
      failure: reason,
      pendingZdrEnabled: state.pendingZdrEnabled,
    );
  }

  void _observe(Future<PrivacyPolicySnapshot> pending) {
    unawaited(
      pending.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          final reason = error is PrivacyPolicyUnavailableException
              ? enumToken(error.reason.name)
              : 'unavailable';
          AppLogger.instance.event(
            LogEvents.uiPrivacySettingBlocked,
            fields: {
              'setting': LogValue.token('zero_data_retention'),
              'reason': LogValue.token(reason),
            },
          );
        },
      ),
    );
  }

  /// Saves a choice with acknowledged backing-store readback before admission.
  Future<void> setZdrEnabled(bool enabled) {
    final identity = _identity;
    final token = _buildToken;
    if (token == null) {
      return Future<void>.error(
        const PrivacyPolicyUnavailableException(
          PrivacyPolicyUnavailableReason.contextChanged,
        ),
      );
    }
    final revision = ++_editRevision;
    _signalAuthorityChanged();
    _resolved = false;
    state = PrivacySettings(zdrEnabled: enabled, pendingZdrEnabled: enabled);
    final preferences = ref.read(localDataPreferencesProvider(identity));
    final pending = _persist(
      identity,
      token,
      revision,
      enabled,
      preferences,
      _writes,
    );
    _ready = pending;
    _observe(pending);
    // Serializing storage preserves latest-edit ordering. The observer above
    // reports failure; callers retain the original typed failed Future.
    _writes = pending.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.storagePolicyMutationTimedOut
              : LogEvents.storagePolicyMutationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'privacy_settings_provider',
            operation: 'set_zdr_enabled',
            category: 'storage',
          ),
        );
      },
    );
    return pending.then<void>((_) {});
  }

  Future<PrivacyPolicySnapshot> _persist(
    LocalDataIdentity identity,
    Object token,
    int revision,
    bool enabled,
    Future<LocalDataPreferences> preferences,
    Future<void> previousWrite,
  ) async {
    final settled = Completer<void>();
    void Function()? removeCloseHook;
    try {
      _requireCurrent(identity, token, revision);
      // Admission protects synchronous owner registration only. The close
      // hook joins the real native preference effect after that lease closes.
      final lease = _admission.acquire(identity);
      try {
        removeCloseHook = _admission.addCloseHook(() => settled.future);
      } finally {
        lease.release();
      }
      await previousWrite;
      _requireCurrent(identity, token, revision);
      final prefs = await preferences;
      _requireCurrent(identity, token, revision);
      if (!await prefs.setBool(_zdrEnabledKey, enabled)) {
        throw const PrivacyPolicyUnavailableException(
          PrivacyPolicyUnavailableReason.persistenceFailed,
        );
      }
      await prefs.reload();
      if (prefs.getBool(_zdrEnabledKey) != enabled) {
        throw const PrivacyPolicyUnavailableException(
          PrivacyPolicyUnavailableReason.persistenceFailed,
        );
      }
      _requireCurrent(identity, token, revision);
      _resolved = true;
      state = PrivacySettings(
        zdrEnabled: enabled,
        resolution: PrivacyPolicyResolution.resolved,
      );
      AppLogger.instance.event(
        LogEvents.uiPrivacySettingsObserved,
        fields: {
          'setting': LogValue.token('zero_data_retention'),
          'enabled': LogValue.flag(enabled),
          'source': LogValue.token('user'),
        },
      );
      return _snapshot(identity, token, revision, enabled);
    } catch (error) {
      final reason = error is PrivacyPolicyUnavailableException
          ? error.reason
          : PrivacyPolicyUnavailableReason.persistenceFailed;
      _failIfOwned(identity, token, revision, reason);
      throw PrivacyPolicyUnavailableException(reason);
    } finally {
      settled.complete();
      removeCloseHook?.call();
    }
  }
}

/// Explicit privacy-policy UI state and owned load/save operations.
final privacySettingsProvider =
    NotifierProvider<PrivacySettingsNotifier, PrivacySettings>(
      PrivacySettingsNotifier.new,
    );

/// Conservative model-filter view; content requests require
/// [PrivacySettingsNotifier.waitForLoad].
/// Unknown policy can narrow the visible catalog, never permit retention.
final zdrEnabledProvider = Provider<bool>((ref) {
  final setting = ref.watch(privacySettingsProvider);
  return !setting.isResolved || setting.zdrEnabled;
});
