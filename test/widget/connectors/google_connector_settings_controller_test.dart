// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_scheduler.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_consent_plan.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';

void main() {
  test('usable product access comes from the displayed connected row', () {
    final allScopes = googleConnectorScopeRegistry
        .expand((group) => group.requiredScopes)
        .toList();
    for (final status in ConnectorAccountStatus.values) {
      final snapshot = GoogleConnectorSettingsSnapshot.fromAccounts(
        accounts: [_account(status: status, scopes: allScopes)],
        cursors: [],
      );
      for (final product in GoogleConnectorProduct.values) {
        final access = snapshot.productAccess[product]!;
        expect(access.readGranted, status == ConnectorAccountStatus.connected);
        expect(
          access.writeGranted,
          status == ConnectorAccountStatus.connected && access.writeSupported,
        );
      }
      expect(snapshot.grantedProducts, GoogleConnectorProduct.values.toSet());
    }
  });

  test('newer displayed row cannot borrow Calendar grants from other rows', () {
    final primary = _account(
      id: 2,
      scopes: GoogleConnectorOperation.calendarEventsRead.requiredScopes,
    );
    final snapshot = GoogleConnectorSettingsSnapshot.fromAccounts(
      accounts: [
        _account(
          scopes: GoogleConnectorOperation.calendarListRead.requiredScopes,
        ),
        _account(
          id: 3,
          disconnected: true,
          scopes: googleConnectorScopeRegistry
              .expand((group) => group.requiredScopes)
              .toList(),
        ),
        primary,
      ],
      cursors: [],
    );
    expect(snapshot.primaryAccount, same(primary));
    expect(snapshot.accountDisplayLabel, 'person-2@example.test');
    expect(snapshot.calendarKnownEventsOnly, isTrue);
    final calendar = snapshot.productAccess[GoogleConnectorProduct.calendar]!;
    expect(calendar.readGranted, isFalse);
    expect(calendar.writeGranted, isFalse);
  });

  for (final action in [
    'refresh',
    'connect',
    'reconnect',
    'disconnect',
    'grant',
  ]) {
    for (final fail in [false, true]) {
      test('$action settles after disposal (failure=$fail)', () async {
        final pending = Completer<void>();
        final service = _PendingAccountService(pending.future);
        final scheduler = _PendingScheduler(pending.future);
        final container = ProviderContainer(
          overrides: [
            googleConnectorAccountServiceProvider.overrideWithValue(service),
            connectorMetadataSyncSchedulerProvider.overrideWithValue(scheduler),
          ],
        );
        addTearDown(container.dispose);
        var writes = 0;
        final subscription = container.listen(
          googleConnectorSettingsControllerProvider,
          (_, _) => writes++,
        );
        final controller = container.read(
          googleConnectorSettingsControllerProvider.notifier,
        );
        final result = switch (action) {
          'refresh' => controller.refreshMetadata(),
          'connect' => controller.connect(_plan('connect')),
          'reconnect' => controller.reconnect(_plan('reconnect')),
          'disconnect' => controller.disconnect(),
          _ => controller.grantWriteAccess(
            GoogleConnectorProduct.gmail,
            _plan('grant'),
          ),
        };
        expect(
          container.read(googleConnectorSettingsControllerProvider).isBusy,
          isTrue,
        );
        final beforeDisposal = writes;
        // Remove the screen's listener while the external operation is held.
        subscription.close();
        await container.pump();
        expect(
          container.exists(googleConnectorSettingsControllerProvider),
          isFalse,
        );
        final settled = expectLater(
          result,
          completion(
            fail
                ? GoogleConnectorSettingsActionResult.failed
                : GoogleConnectorSettingsActionResult.success,
          ),
        );
        if (fail) {
          pending.completeError(StateError('synthetic operation failure'));
        } else {
          pending.complete();
        }
        await settled;
        expect(writes, beforeDisposal);
        expect(
          container.exists(googleConnectorSettingsControllerProvider),
          isFalse,
        );
      });
    }
  }

  for (final action in ['refresh', 'connect', 'disconnect', 'grant']) {
    test('$action failure stays visible and logs no raw error', () async {
      final pending = Completer<void>();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          googleConnectorAccountServiceProvider.overrideWithValue(
            _PendingAccountService(pending.future),
          ),
          connectorMetadataSyncSchedulerProvider.overrideWithValue(
            _PendingScheduler(pending.future),
          ),
        ],
      );
      addTearDown(container.dispose);
      final states = <bool>[];
      container.listen(
        googleConnectorSettingsControllerProvider,
        (_, next) => states.add(next.isBusy),
      );
      final controller = container.read(
        googleConnectorSettingsControllerProvider.notifier,
      );
      final result = switch (action) {
        'refresh' => controller.refreshMetadata(),
        'connect' => controller.connect(_plan('connect')),
        'disconnect' => controller.disconnect(),
        _ => controller.grantWriteAccess(
          GoogleConnectorProduct.gmail,
          _plan('grant'),
        ),
      };
      pending.completeError(StateError('PRIVATE_GOOGLE_ERROR_MARKER'));
      expect(await result, GoogleConnectorSettingsActionResult.failed);
      expect(states, [true, false]);
      expect(
        lines.any(
          (line) =>
              line.contains('event=${LogEvents.authConnectorActionFailed.id}'),
        ),
        isTrue,
      );
      expect(lines.join(), isNot(contains('PRIVATE_GOOGLE_ERROR_MARKER')));
    });
  }

  for (final action in ['connect', 'reconnect', 'grant']) {
    for (final (error, expected) in const [
      (
        GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.userCancelled,
        ),
        GoogleConnectorSettingsActionResult.cancelled,
      ),
      (
        GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.authUnavailable,
        ),
        GoogleConnectorSettingsActionResult.unavailable,
      ),
      (
        GoogleConnectorConsentException.accountMismatch(),
        GoogleConnectorSettingsActionResult.accountMismatch,
      ),
      (
        GoogleConnectorConsentException.partialGrant(
          requiredScopes: [],
          missingScopes: [],
        ),
        GoogleConnectorSettingsActionResult.partialGrant,
      ),
      (
        GoogleConnectorConsentException.stalePlan(),
        GoogleConnectorSettingsActionResult.failed,
      ),
    ]) {
      test('$action keeps ${expected.name} after disposal', () async {
        final pending = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            googleConnectorAccountServiceProvider.overrideWithValue(
              _PendingAccountService(pending.future),
            ),
            connectorMetadataSyncSchedulerProvider.overrideWithValue(
              _PendingScheduler(pending.future),
            ),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          googleConnectorSettingsControllerProvider,
          (_, _) {},
        );
        final controller = container.read(
          googleConnectorSettingsControllerProvider.notifier,
        );
        final plan = _plan(action);
        final result = switch (action) {
          'connect' => controller.connect(plan),
          'reconnect' => controller.reconnect(plan),
          _ => controller.grantWriteAccess(GoogleConnectorProduct.gmail, plan),
        };
        subscription.close();
        await container.pump();
        pending.completeError(error);
        expect(await result, expected);
      });
    }
  }

  test(
    'stale preparation logs a diagnostic and has no plan to submit',
    () async {
      final pending = Completer<void>();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          googleConnectorAccountServiceProvider.overrideWithValue(
            _PendingAccountService(pending.future),
          ),
          connectorMetadataSyncSchedulerProvider.overrideWithValue(
            _PendingScheduler(pending.future),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(googleConnectorSettingsControllerProvider, (_, _) {});
      final controller = container.read(
        googleConnectorSettingsControllerProvider.notifier,
      );
      final prepared = controller.prepareConsent(targetAccount: _account());
      expect(
        container.read(googleConnectorSettingsControllerProvider).isBusy,
        isTrue,
      );
      pending.completeError(const GoogleConnectorConsentException.stalePlan());
      expect(await prepared, isNull);
      expect(
        container.read(googleConnectorSettingsControllerProvider).isBusy,
        isFalse,
      );
      expect(
        lines.join(),
        contains('event=${LogEvents.authConnectorActionFailed.id}'),
      );
      expect(lines.join(), contains('phase=settings_prepare_consent'));
    },
  );

  for (final alreadyRunning in [false, true]) {
    test(
      'refresh keeps its result after disposal (busy=$alreadyRunning)',
      () async {
        final pending = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            googleConnectorAccountServiceProvider.overrideWithValue(
              _PendingAccountService(pending.future),
            ),
            connectorMetadataSyncSchedulerProvider.overrideWithValue(
              _PendingScheduler(
                pending.future,
                alreadyRunning: alreadyRunning,
                failedJob: !alreadyRunning,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          googleConnectorSettingsControllerProvider,
          (_, _) {},
        );
        final result = container
            .read(googleConnectorSettingsControllerProvider.notifier)
            .refreshMetadata();
        subscription.close();
        await container.pump();
        pending.complete();
        expect(await result, GoogleConnectorSettingsActionResult.failed);
      },
    );
  }
}

ConnectorAccountSummary _account({
  int id = 1,
  ConnectorAccountStatus status = ConnectorAccountStatus.connected,
  List<String> scopes = const [],
  bool disconnected = false,
}) => ConnectorAccountSummary(
  id: id,
  accountUuid: 'local-$id',
  provider: ConnectorProviderType.googleCalendar,
  status: status,
  displayEmail: 'person-$id@example.test',
  grantedScopes: scopes,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026, 1, id),
  disconnectedAt: disconnected ? DateTime.utc(2026, 2) : null,
);

GoogleConnectorConsentPlan _plan(String action) => GoogleConnectorConsentPlan(
  targetAccount: action == 'connect' ? null : _account(),
  targetProviderAccountIdHash: action == 'connect' ? null : 'synthetic-hash',
  writeProduct: action == 'grant' ? GoogleConnectorProduct.gmail : null,
  desktop: false,
);

class _PendingAccountService implements GoogleConnectorAccountService {
  _PendingAccountService(this.pending);
  final Future<void> pending;

  @override
  Future<GoogleConnectorConsentPlan> consentPlan({
    ConnectorAccountSummary? targetAccount,
    GoogleConnectorProduct? writeProduct,
  }) async {
    await pending;
    return GoogleConnectorConsentPlan(
      targetAccount: targetAccount,
      targetProviderAccountIdHash: 'synthetic-hash',
      writeProduct: writeProduct,
      desktop: false,
    );
  }

  @override
  Future<List<ConnectorAccountSummary>> connect({
    GoogleConnectorConsentPlan? plan,
    GoogleConnectorAuthMode mode = GoogleConnectorAuthMode.interactive,
  }) async {
    await pending;
    return const [];
  }

  @override
  Future<List<ConnectorAccountSummary>> reconnect(
    GoogleConnectorConsentPlan plan,
  ) => connect(plan: plan);

  @override
  Future<List<ConnectorAccountSummary>> grantWriteAccess({
    required GoogleConnectorProduct product,
    GoogleConnectorConsentPlan? plan,
    GoogleConnectorAuthMode mode = GoogleConnectorAuthMode.interactive,
  }) async {
    await pending;
    return const [];
  }

  @override
  Future<void> disconnect() => pending;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PendingScheduler implements ConnectorMetadataSyncScheduler {
  _PendingScheduler(
    this.pending, {
    this.alreadyRunning = false,
    this.failedJob = false,
  });
  final Future<void> pending;
  final bool alreadyRunning;
  final bool failedJob;

  @override
  void cancelActiveSyncs() {}

  @override
  Future<ConnectorMetadataSyncResult> refreshAll({
    ConnectorMetadataSyncTrigger trigger = ConnectorMetadataSyncTrigger.manual,
    Set<ConnectorProviderType>? providers,
    int? accountId,
    int pageSize = connectorMetadataSyncDefaultPageSize,
    int maxPagesPerJob = connectorMetadataSyncDefaultMaxPagesPerJob,
    bool ignoreBackoff = false,
    ConnectorMetadataSyncCancellationToken? cancellationToken,
  }) async {
    await pending;
    return ConnectorMetadataSyncResult(
      trigger: trigger,
      jobs: [
        if (failedJob)
          const ConnectorMetadataSyncJobSummary(
            provider: ConnectorProviderType.gmail,
            itemKind: ConnectorItemKind.message,
            status: ConnectorMetadataSyncJobStatus.failed,
            itemsUpserted: 0,
            pagesFetched: 0,
            duration: Duration.zero,
          ),
      ],
      duration: Duration.zero,
      alreadyRunning: alreadyRunning,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
