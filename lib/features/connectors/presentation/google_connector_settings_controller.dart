// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/local_data/local_data_partition_controller.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

import '../data/google/google_connector_account_service.dart';
import '../data/google/google_connector_auth_models.dart';
import '../data/repositories/connector_repository.dart';
import '../data/sync/connector_metadata_sync_models.dart';
import '../data/sync/connector_metadata_sync_scheduler.dart';
import '../domain/google_connector_consent_plan.dart';
import '../domain/google_connector_scope_registry.dart';
import '../domain/models/connector_models.dart';

final googleConnectorSettingsSnapshotProvider =
    StreamProvider.autoDispose<GoogleConnectorSettingsSnapshot>((ref) {
      final repository = ref.watch(connectorRepositoryProvider);
      final service = ref.watch(googleConnectorAccountServiceProvider);
      return repository.watchAccounts().asyncMap((_) async {
        final googleAccounts = await service.listAccounts();
        final cursors = <ConnectorSyncCursorSummary>[];
        for (final account in googleAccounts) {
          cursors.addAll(await repository.listCursors(accountId: account.id));
        }
        return GoogleConnectorSettingsSnapshot.fromAccounts(
          accounts: googleAccounts,
          cursors: cursors,
        );
      });
    });

final googleConnectorSettingsControllerProvider =
    NotifierProvider.autoDispose<
      GoogleConnectorSettingsController,
      GoogleConnectorSettingsActionState
    >(GoogleConnectorSettingsController.new);

enum GoogleConnectorSettingsStatus {
  disconnected,
  connected,
  reconnectRequired,
  error,
  disconnecting,
}

enum GoogleConnectorSettingsActionResult {
  success,
  cancelled,
  unavailable,
  accountMismatch,
  partialGrant,
  failed,
}

class GoogleConnectorSettingsSnapshot {
  const GoogleConnectorSettingsSnapshot({
    required this.accounts,
    required this.status,
    required this.grantedProducts,
    this.productAccess = const {},
    this.primaryAccount,
    this.lastRefreshAt,
  });

  factory GoogleConnectorSettingsSnapshot.fromAccounts({
    required List<ConnectorAccountSummary> accounts,
    required List<ConnectorSyncCursorSummary> cursors,
  }) {
    final activeAccounts = accounts
        .where((account) => account.disconnectedAt == null)
        .toList(growable: false);
    final primaryAccount = _primaryAccount(activeAccounts);
    return GoogleConnectorSettingsSnapshot(
      accounts: activeAccounts,
      status: _statusFor(activeAccounts),
      primaryAccount: primaryAccount,
      grantedProducts: _grantedProducts(primaryAccount),
      productAccess: _productAccess(primaryAccount),
      lastRefreshAt: _latestCompletedRefresh(cursors),
    );
  }

  static const empty = GoogleConnectorSettingsSnapshot(
    accounts: [],
    status: GoogleConnectorSettingsStatus.disconnected,
    grantedProducts: {},
  );

  final List<ConnectorAccountSummary> accounts;
  final ConnectorAccountSummary? primaryAccount;
  final GoogleConnectorSettingsStatus status;
  final Set<GoogleConnectorProduct> grantedProducts;

  /// Usable grants for [primaryAccount], the account shown in Settings.
  final Map<GoogleConnectorProduct, GoogleConnectorProductAccess> productAccess;
  final DateTime? lastRefreshAt;

  bool get hasAccounts => accounts.isNotEmpty;

  bool get calendarKnownEventsOnly {
    final account = primaryAccount;
    if (account == null || account.status != ConnectorAccountStatus.connected) {
      return false;
    }
    return hasRequiredGoogleConnectorScopes(
          grantedScopes: account.grantedScopes,
          operation: GoogleConnectorOperation.calendarEventsRead,
        ) &&
        !hasRequiredGoogleConnectorScopes(
          grantedScopes: account.grantedScopes,
          operation: GoogleConnectorOperation.calendarListRead,
        );
  }

  bool get canConnect => status == GoogleConnectorSettingsStatus.disconnected;

  bool get canReconnect =>
      status == GoogleConnectorSettingsStatus.connected ||
      status == GoogleConnectorSettingsStatus.reconnectRequired ||
      status == GoogleConnectorSettingsStatus.error;

  bool get canDisconnect => hasAccounts;

  String? get accountDisplayLabel {
    final account = primaryAccount;
    if (account == null) return null;
    return account.displayEmail ?? account.displayName;
  }
}

class GoogleConnectorSettingsActionState {
  const GoogleConnectorSettingsActionState({this.isBusy = false});

  final bool isBusy;

  GoogleConnectorSettingsActionState copyWith({bool? isBusy}) {
    return GoogleConnectorSettingsActionState(isBusy: isBusy ?? this.isBusy);
  }
}

class GoogleConnectorSettingsController
    extends Notifier<GoogleConnectorSettingsActionState> {
  late GoogleConnectorAccountService _service;
  late ConnectorMetadataSyncScheduler _metadataSyncScheduler;

  void _onChanged() {
    // The account operation may finish after the settings screen has closed.
    if (ref.mounted) ref.invalidate(googleConnectorSettingsSnapshotProvider);
  }

  @override
  GoogleConnectorSettingsActionState build() {
    _service = ref.watch(googleConnectorAccountServiceProvider);
    _metadataSyncScheduler = ref.watch(connectorMetadataSyncSchedulerProvider);
    return const GoogleConnectorSettingsActionState();
  }

  Future<GoogleConnectorConsentPlan?> prepareConsent({
    required ConnectorAccountSummary? targetAccount,
    GoogleConnectorProduct? writeProduct,
  }) async {
    if (state.isBusy) return null;
    state = state.copyWith(isBusy: true);
    try {
      return await _service.consentPlan(
        targetAccount: targetAccount,
        writeProduct: writeProduct,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {'phase': LogValue.token('settings_prepare_consent')},
        error: error is GoogleConnectorAuthException
            ? error
            : const GoogleConnectorAuthException(
                type: GoogleConnectorAuthErrorType.providerError,
              ),
      );
      return null;
    } finally {
      if (ref.mounted) state = state.copyWith(isBusy: false);
    }
  }

  Future<GoogleConnectorSettingsActionResult> connect(
    GoogleConnectorConsentPlan plan,
  ) => _submitConsent(
    () => _service.connect(plan: plan),
    phase: 'settings_connect',
  );

  Future<GoogleConnectorSettingsActionResult> reconnect(
    GoogleConnectorConsentPlan plan,
  ) =>
      _submitConsent(() => _service.reconnect(plan), phase: 'settings_connect');

  Future<GoogleConnectorSettingsActionResult> grantWriteAccess(
    GoogleConnectorProduct product,
    GoogleConnectorConsentPlan plan,
  ) => _submitConsent(
    () => _service.grantWriteAccess(product: product, plan: plan),
    phase: 'settings_grant_write_access',
  );

  Future<GoogleConnectorSettingsActionResult> disconnect() async {
    if (state.isBusy) return GoogleConnectorSettingsActionResult.failed;
    state = state.copyWith(isBusy: true);
    try {
      _metadataSyncScheduler.cancelActiveSyncs();
      await _service.disconnect();
      _onChanged();
      return GoogleConnectorSettingsActionResult.success;
    } catch (_) {
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {'phase': LogValue.token('settings_disconnect')},
      );
      return GoogleConnectorSettingsActionResult.failed;
    } finally {
      if (ref.mounted) state = state.copyWith(isBusy: false);
    }
  }

  Future<GoogleConnectorSettingsActionResult> refreshMetadata() async {
    if (state.isBusy) return GoogleConnectorSettingsActionResult.failed;
    state = state.copyWith(isBusy: true);
    try {
      final result = await _metadataSyncScheduler.refreshAll(
        trigger: ConnectorMetadataSyncTrigger.manual,
      );
      _onChanged();
      if (result.alreadyRunning ||
          result.failedJobs > 0 ||
          result.cancelledJobs > 0) {
        return GoogleConnectorSettingsActionResult.failed;
      }
      return GoogleConnectorSettingsActionResult.success;
    } catch (_) {
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {'phase': LogValue.token('settings_refresh_metadata')},
      );
      return GoogleConnectorSettingsActionResult.failed;
    } finally {
      if (ref.mounted) state = state.copyWith(isBusy: false);
    }
  }

  Future<GoogleConnectorSettingsActionResult> _submitConsent(
    Future<List<ConnectorAccountSummary>> Function() submit, {
    required String phase,
  }) async {
    if (state.isBusy) return GoogleConnectorSettingsActionResult.failed;
    state = state.copyWith(isBusy: true);
    try {
      await submit();
      _onChanged();
      return GoogleConnectorSettingsActionResult.success;
    } on GoogleConnectorConsentException catch (error) {
      // The service reports the terminal consent publication outcome.
      return switch (error.failure) {
        GoogleConnectorConsentFailure.accountMismatch =>
          GoogleConnectorSettingsActionResult.accountMismatch,
        GoogleConnectorConsentFailure.partialGrant =>
          GoogleConnectorSettingsActionResult.partialGrant,
        GoogleConnectorConsentFailure.stalePlan =>
          GoogleConnectorSettingsActionResult.failed,
      };
    } on GoogleConnectorAuthException catch (error) {
      return switch (error.type) {
        GoogleConnectorAuthErrorType.userCancelled =>
          GoogleConnectorSettingsActionResult.cancelled,
        GoogleConnectorAuthErrorType.authUnavailable =>
          GoogleConnectorSettingsActionResult.unavailable,
        _ => GoogleConnectorSettingsActionResult.failed,
      };
      // log-hygiene: ignore GoogleConnectorAccountService._authorizeAndPersist reports consent cancellation before rethrowing.
    } on GoogleConnectorOperationCancelledException {
      return GoogleConnectorSettingsActionResult.cancelled;
    } catch (error) {
      // The service owns the correlated admission-refusal diagnostic.
      if (error is! LocalDataWorkAdmissionException) {
        AppLogger.instance.event(
          LogEvents.authConnectorActionFailed,
          fields: {'phase': LogValue.token(phase)},
        );
      }
      return GoogleConnectorSettingsActionResult.failed;
    } finally {
      if (ref.mounted) state = state.copyWith(isBusy: false);
    }
  }
}

GoogleConnectorSettingsStatus _statusFor(
  List<ConnectorAccountSummary> accounts,
) {
  if (accounts.isEmpty) return GoogleConnectorSettingsStatus.disconnected;
  final statuses = accounts.map((account) => account.status).toSet();
  if (statuses.contains(ConnectorAccountStatus.disconnecting)) {
    return GoogleConnectorSettingsStatus.disconnecting;
  }
  if (statuses.contains(ConnectorAccountStatus.authRequired) ||
      statuses.contains(ConnectorAccountStatus.authExpired)) {
    return GoogleConnectorSettingsStatus.reconnectRequired;
  }
  if (statuses.contains(ConnectorAccountStatus.error) ||
      statuses.contains(ConnectorAccountStatus.unknown)) {
    return GoogleConnectorSettingsStatus.error;
  }
  if (statuses.contains(ConnectorAccountStatus.connected)) {
    return GoogleConnectorSettingsStatus.connected;
  }
  return GoogleConnectorSettingsStatus.disconnected;
}

ConnectorAccountSummary? _primaryAccount(
  List<ConnectorAccountSummary> accounts,
) {
  if (accounts.isEmpty) return null;
  final sorted = [...accounts]
    ..sort((a, b) {
      final connectedCompare = _statusRank(
        a.status,
      ).compareTo(_statusRank(b.status));
      if (connectedCompare != 0) return connectedCompare;
      return b.updatedAt.compareTo(a.updatedAt);
    });
  return sorted.first;
}

int _statusRank(ConnectorAccountStatus status) {
  return switch (status) {
    ConnectorAccountStatus.connected => 0,
    ConnectorAccountStatus.authRequired => 1,
    ConnectorAccountStatus.authExpired => 1,
    ConnectorAccountStatus.error => 2,
    ConnectorAccountStatus.disconnecting => 3,
    ConnectorAccountStatus.unknown => 4,
  };
}

Set<GoogleConnectorProduct> _grantedProducts(ConnectorAccountSummary? account) {
  final grantedScopes = normalizeGoogleConnectorScopes(
    account?.grantedScopes ?? const [],
  ).toSet();
  return {
    for (final group in googleConnectorScopeRegistry)
      if (group.requiredScopes.any(grantedScopes.contains)) group.product,
  };
}

Map<GoogleConnectorProduct, GoogleConnectorProductAccess> _productAccess(
  ConnectorAccountSummary? account,
) {
  final scopes =
      account != null && account.status == ConnectorAccountStatus.connected
      ? account.grantedScopes
      : const <String>[];
  return Map.unmodifiable({
    for (final product in GoogleConnectorProduct.values)
      product: googleConnectorProductAccess(
        grantedScopes: scopes,
        product: product,
      ),
  });
}

DateTime? _latestCompletedRefresh(List<ConnectorSyncCursorSummary> cursors) {
  DateTime? latest;
  for (final cursor in cursors) {
    final completedAt = cursor.lastCompletedAt;
    if (completedAt == null) continue;
    if (latest == null || completedAt.isAfter(latest)) {
      latest = completedAt;
    }
  }
  return latest;
}
