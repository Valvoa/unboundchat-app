// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart'
    show ConversationListAvailability;
import 'package:unboundchat/features/chat/domain/engine_ref.dart'
    show HermesEngine;
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/hermes_binding_migration_registry_provider.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter/services.dart'
    show EventChannel, MethodCall, MethodChannel;
import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/hermes/hermes_ios_apns.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show
        HermesGatewayAvailability,
        HermesMessageDirection,
        HermesOutboxState,
        HermesStoredPromptPendingState,
        HermesRecoveryState,
        MessageStatus;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_removed_agents.dart';
import 'package:unboundchat/features/hermes/hermes_runtime_sync_status.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_preview_veto.dart';
import 'package:unboundchat/home_shell_hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'package:unboundchat/services/installation/'
    'installation_identity_service.dart';
import 'package:unboundchat/services/subscription/device_session_availability.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_departure_auth.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/hermes_send_fixture.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/test_database.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.fromValues(
          DeploymentFixtures.values('production')
            ..[BackendBuildProfileDefines.hermesEnvironment] = 'off',
        ),
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  // Legacy fixtures have no paired gateways in the protected mode store.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('B1-b signOut restores ordinary preview admission', () async {
    final fixture = await _MatrixRelayFixture.startConcrete();
    final container = fixture.container;
    final auth = Supabase.instance.client.auth;
    final session = auth.currentSession;
    final partition = container.read(localDataPartitionControllerProvider);
    final veto = container.read(hermesPreviewVetoProvider);
    final registration = container.read(hermesPreviewRegistrationProvider);
    final preview = fixture.preview;
    final original = preview.requestLifetimes.single;
    final owner = container.read(hermesAdmittedPreviewOwnerProvider);
    final service = container.read(syncAuthProvider);
    final initialWork = fixture.spontaneousWork;
    Object? workAtFailure;

    await fixture.failDrain(
      service.signOut,
      beforeThrow: () {
        workAtFailure = (
          fixture.spontaneousWork,
          fixture.httpProbe!.requests.length,
        );
      },
    );
    await container.pump();
    expect(fixture.sdkLogoutCalls, 0);
    expect(auth.currentSession, same(session));
    expect(auth.currentUser?.id, _MatrixRelayFixture.account);
    expect(container.read(localDataIdentityProvider), partition.activeIdentity);
    expect(partition.activeIdentity.userId, session!.user.id);
    expect(partition.isReady, isTrue);
    expect(
      container.read(localDataPartitionControllerProvider),
      same(partition),
    );
    expect((
      fixture.spontaneousWork,
      fixture.httpProbe!.requests.length,
    ), workAtFailure);
    expect(fixture.spontaneousWork, (
      restarts: initialWork.restarts,
      sessionBuilds: initialWork.sessionBuilds,
      reconciliations: initialWork.reconciliations,
      nativeCalls: initialWork.nativeCalls + 1,
    ));
    expect(preview.closedLifetimes, [original]);
    final before = preview.admissions;
    expect(before, (1, 1));
    await fixture.probeManagement(allowed: true);
    await fixture.probeRelayRebuild(allowed: true);
    expect(preview.admissions, before);
    expect(container.read(hermesPreviewVetoProvider), same(veto));
    expect(
      container.read(hermesPreviewRegistrationProvider),
      same(registration),
    );
    expect(container.read(hermesAdmittedPreviewOwnerProvider), same(owner));
    expect(auth.currentSession, same(session));
    expect(fixture.sdkLogoutCalls, 0);
    expect(
      container.read(localDataPartitionControllerProvider),
      same(partition),
    );
    await fixture.expectSavedChoice();
    final markerWrites = preview.markerWrites;
    // ignore: avoid_print, Required receipt marker for the guarded parent run.
    print('B1B G12 preconditions passed');

    await fixture.reconcileUnchanged();
    expect(
      preview.enabledRequests - before.$1,
      1,
      reason: '1 enabled request ожидался, 0 получено',
    );
    await fixture.expectFreshReceipt(original, before);
    expect(preview.markerWrites, markerWrites);
    expect(container.read(hermesPreviewVetoProvider), same(veto));
    await fixture.expectSavedChoice();
    fixture.expectRelease('ok', 'released_preview_rearmed', caseId: 'signOut');
  });

  for (final variant in ['pre-existing', 'competing', 'same-group']) {
    test(
      'grouped departure preserves preview close ownership: $variant',
      () async {
        final fixture = await _MatrixRelayFixture.startConcrete();
        final preview = fixture.preview;
        final original = preview.requestLifetimes.single;
        if (variant == 'pre-existing') await fixture.closePreview();
        final lease = await fixture.coordinator.beginAuthDeparture();
        await fixture.failGrouped(lease);
        if (variant == 'competing') await fixture.closePreview();
        if (variant == 'same-group') await fixture.failGrouped(lease);
        expect(preview.closedLifetimes, [original, original]);

        final before = preview.admissions;
        lease.release();
        await fixture.container.pump();
        await fixture.probeManagement(allowed: true);
        await fixture.probeRelayRebuild(allowed: true);
        await fixture.reconcileUnchanged();
        if (variant == 'same-group') {
          expect(
            preview.enabledRequests - before.$1,
            1,
            reason:
                'Repeated grouped preparation must allow one enabled preview request',
          );
          await fixture.expectFreshReceipt(original, before);
          fixture.expectRelease(
            'ok',
            'released_preview_rearmed',
            caseId: 'group-close/$variant',
          );
        } else {
          expect(preview.admissions, before);
          expect(fixture.releaseEvents, [
            contains('event=sync.authentication.started '),
            contains('event=sync.authentication.ok '),
          ]);
        }
      },
    );
  }

  for (final variant in [
    'external',
    'terminal-response',
    'authorization-response',
    'terminal-fact',
    'authorization-fact',
  ]) {
    test('grouped departure stays fenced after $variant', () async {
      final fixture = await _MatrixRelayFixture.startConcrete();
      final terminal = variant.startsWith('terminal');
      final response = variant.endsWith('-response');
      final finishResponse = response
          ? await fixture.holdConcreteManagementRejection(terminal: terminal)
          : null;
      final lease = await fixture.coordinator.beginAuthDeparture();
      await fixture.failGrouped(lease, firstDrain: response);
      fixture.expectGroupRetired();
      final before = fixture.preview.admissions;
      final authority = fixture.container.read(hermesAccountAuthorityProvider);
      if (variant == 'external') {
        // An independent relay fence leaves the group's preview retirement intact.
        await fixture.failDrain(() => fixture.coordinator.prepare());
      } else {
        if (finishResponse != null) {
          await finishResponse();
        } else if (terminal) {
          authority.observeTerminalAccount();
        } else {
          authority.observeRemoteAuthorizationRejection();
        }
        expect(
          (authority.terminal, authority.authorizationRejected),
          (terminal, !terminal),
        );
      }
      expect(fixture.preview.closedLifetimes, fixture.preview.requestLifetimes);

      lease.release();
      await fixture.container.pump();
      await fixture.probeManagement(
        allowed: false,
        rejection: terminal && response
            ? HermesManagementRepositoryFailure.accountDeleting
            : HermesManagementRepositoryFailure.departureFenced,
      );
      await fixture.probeRelayRebuild(allowed: false);
      await fixture.probeRetiredPreview();
      expect(fixture.preview.admissions, before);
      fixture.expectRelease(
        'blocked',
        variant == 'external'
            ? 'no_relay_right'
            : terminal
            ? 'terminal_account'
            : 'authorization_rejected',
        caseId: 'group-veto/$variant',
      );
    });
  }

  for (final variant in ['same-scope', 'different-scope', 'unbind']) {
    test('grouped departure release stays closed after $variant', () async {
      final fixture = await _MatrixRelayFixture.startConcrete();
      final container = fixture.container;
      final partition = container.read(localDataPartitionControllerProvider);
      final former = container.read(hermesManagementRemoteRepositoryProvider)!;
      final binding = fixture.validDepartureBinding;
      final authority = container.read(hermesAccountAuthorityProvider);
      final lease = await fixture.coordinator.beginAuthDeparture();
      await fixture.failGrouped(lease);
      fixture.expectGroupRetired();
      final before = fixture.preview.admissions;
      final pushBefore = fixture.httpProbe!.pushWrites.length;
      expect(fixture.validDepartureBinding, same(binding));

      final unbind = variant == 'unbind';
      if (unbind) {
        await fixture.setRelayAvailable(false);
        expect(
          container.read(hermesManagementRemoteRepositoryProvider),
          isNull,
        );
      } else {
        if (variant == 'different-scope') {
          container.invalidate(hermesAccountAuthorityProvider);
        } else {
          container.invalidate(hermesRelayLocalDeviceIdProvider);
        }
        await fixture.probeRelayRebuild(allowed: false);
        expect(fixture.validDepartureBinding, isNot(same(binding)));
        expect(
          container.read(hermesAccountAuthorityProvider),
          variant == 'same-scope' ? same(authority) : isNot(same(authority)),
        );
        expect(await fixture.fidSource.currentToken(), isNotNull);
      }

      lease.release();
      await container.pump();
      expect(
        container.read(localDataPartitionControllerProvider),
        same(partition),
      );
      expect(fixture.preview.closedLifetimes, fixture.preview.requestLifetimes);
      await fixture.probeManagement(allowed: false, repository: former);
      if (!unbind) await fixture.probeManagement(allowed: false);
      await fixture.probeRelayRebuild(allowed: false);
      await fixture.probeRetiredPreview();
      if (unbind) {
        // Restore the transport after lease release. No active group is left
        // to fence this binding, so a revived push right would write here.
        await fixture.setRelayAvailable(true);
        await fixture.probeRelayRebuild(allowed: false);
        expect(fixture.validDepartureBinding, isNot(same(binding)));
        expect(container.read(hermesAccountAuthorityProvider), same(authority));
        await fixture.probeManagement(allowed: false);
        await fixture.probeRetiredPreview();
      }
      expect(
        container.read(localDataPartitionControllerProvider),
        same(partition),
      );
      expect(fixture.preview.closedLifetimes, fixture.preview.requestLifetimes);
      expect(fixture.preview.admissions, before);
      expect(fixture.httpProbe!.pushWrites.length, pushBefore);
      fixture.expectRelease(
        'blocked',
        'binding_changed',
        caseId: 'group-binding/$variant',
      );
    });
  }

  test('preview release throw preserves real management and push', () async {
    final fixture = await _MatrixRelayFixture.startConcrete();
    final lease = await fixture.coordinator.beginAuthDeparture();
    final previewError = StateError(
      'private synthetic preview release sentinel',
    );
    lease.attributePreviewRelease(() => throw previewError);
    await fixture.failGrouped(lease);
    fixture.expectGroupRetired();
    final before = (
      fixture.spontaneousWork,
      fixture.httpProbe!.requests.length,
    );

    lease.release();
    lease.release();
    await fixture.container.pump();
    expect((
      fixture.spontaneousWork,
      fixture.httpProbe!.requests.length,
    ), before);
    await fixture.probeManagement(allowed: true);
    await fixture.probeRelayRebuild(allowed: true);
    final events = fixture.releaseEvents;
    expect(events, hasLength(2));
    final terminal = events.last;
    final fields = _releaseFields(
      terminal,
      terminal: true,
      failed: terminal.contains('event=sync.authentication.failed '),
    );
    expect(
      fields['reason'],
      'preview_rearm_threw',
      reason: 'The observed release failure is confined to preview',
    );
    fixture.expectRelease(
      'failed',
      'preview_rearm_threw',
      caseId: 'group-preview-throw',
    );
    expect(
      fixture.logs.lines.join('\n'),
      isNot(contains(previewError.message)),
    );
    await fixture.probeRetiredPreview();

    final next = await fixture.coordinator.beginAuthDeparture();
    expect(next, isNot(same(lease)));
    next.release();
    expect(fixture.releaseEvents, events);
  });

  test(
    'B1-a matrix 01 queued owned failures release only after the last grant',
    () async {
      const caseId = '01/queued';
      final fixture = await _MatrixRelayFixture.start();
      final initialSession = await fixture.container.read(
        hermesRelaySessionProvider.future,
      );
      final binding = fixture.validDepartureBinding;
      await fixture.control(caseId);
      final controlSession = await fixture.container.read(
        hermesRelaySessionProvider.future,
      );
      expect(controlSession, isNot(same(initialSession)));
      final eligibleToken = await fixture.tokens.currentToken();
      expect(eligibleToken, isNotNull);
      expect(fixture.relay.observedPushTokens.last, eligibleToken);
      expect(fixture.validDepartureBinding, same(binding));

      final first = await fixture.coordinator.beginAuthDeparture();
      final pending = fixture.coordinator.beginAuthDeparture();
      await fixture.failRetainedPreparation(first);
      expect(fixture.validDepartureBinding, same(binding));
      final beforeEarlyRelease = fixture.spontaneousWork;
      final beforeEarlyWrites = fixture.relay.observedPushTokens.length;
      first.release();
      final last = await pending;
      await fixture.container.pump();
      final afterEarlyRelease = fixture.spontaneousWork;
      HermesRelaySession? earlySession;
      try {
        earlySession = await fixture.settleSessionRebuild();
      } finally {
        final earlyDelta =
            fixture.relay.observedPushTokens.length - beforeEarlyWrites;
        debugPrint('U3-PUSH early delta=$earlyDelta');
        expect(earlyDelta, 0);
      }
      expect(earlySession, isNull);
      expect(fixture.validDepartureBinding, same(binding));
      expect(await fixture.tokens.currentToken(), eligibleToken);
      fixture.expectFlat(
        beforeEarlyRelease,
        caseId,
        'early release',
        observed: afterEarlyRelease,
      );
      expect(
        fixture.releaseEvents,
        isEmpty,
        reason: _matrixReason(
          caseId,
          'early release emits zero decision events',
        ),
      );
      await fixture.probeManagement(allowed: false, caseId: caseId);
      await fixture.probePreview(enabled: false, caseId: caseId);

      await fixture.failRetainedPreparation(last);
      expect(fixture.validDepartureBinding, same(binding));
      final beforeFinalRelease = fixture.spontaneousWork;
      final beforeFinalWrites = fixture.relay.observedPushTokens.length;
      last.release();
      await fixture.container.pump();
      final afterFinalRelease = fixture.spontaneousWork;
      final finalSession = await fixture.settleSessionRebuild();
      final finalDelta =
          fixture.relay.observedPushTokens.length - beforeFinalWrites;
      debugPrint('U3-PUSH final delta=$finalDelta');
      expect(finalDelta, 1);
      expect(finalSession, isNotNull);
      expect(finalSession, isNot(same(controlSession)));
      expect(fixture.validDepartureBinding, same(binding));
      expect(fixture.relay.observedPushTokens.last, eligibleToken);
      fixture.expectFlat(
        beforeFinalRelease,
        caseId,
        'final release',
        observed: afterFinalRelease,
      );
      fixture.expectRelease('ok', 'released_relay_only', caseId: caseId);
      await fixture.probeManagement(allowed: true, caseId: caseId);
      await fixture.probePreview(enabled: false, caseId: caseId);
    },
  );
  test('B1-a matrix 02 pre-lease preview retirement stays closed', () async {
    const caseId = '02/pre-lease';
    final fixture = await _MatrixRelayFixture.start();
    await fixture.control(caseId);

    // Only preview is closed here. Management is still dispatchable, so the
    // upcoming group can capture the independent relay right.
    await fixture.closePreview();
    await fixture.probePreview(enabled: false, caseId: caseId);
    await fixture.probeManagement(allowed: true, caseId: caseId);
    expect(await fixture.rebuild(deviceId: null), isNull);

    final lease = await fixture.coordinator.beginAuthDeparture();
    await fixture.failPreparation(lease);
    final before = fixture.spontaneousWork;
    lease.release();
    await fixture.container.pump();
    fixture.expectFlat(
      before,
      caseId,
      'release after the repeated preview close',
    );
    fixture.expectRelease('ok', 'released_relay_only', caseId: caseId);
    await fixture.probeRelayRebuild(allowed: true, caseId: caseId);
    await fixture.probeManagement(allowed: true, caseId: caseId);
    await fixture.probePreview(enabled: false, caseId: caseId);
  });
  for (final variant in [
    'external',
    'terminal-response',
    'authorization-response',
    'terminal-fact',
    'authorization-fact',
  ]) {
    test('B1-a matrix 03 refuses release after $variant', () async {
      final caseId = '03/$variant';
      final fixture = await _MatrixRelayFixture.start();
      await fixture.control(caseId);

      final terminal = variant.startsWith('terminal');
      final response = variant.endsWith('-response');
      final finishResponse = response
          ? await fixture.holdManagementRejection(terminal: terminal)
          : null;
      expect(await fixture.rebuild(deviceId: null), isNull);
      if (variant == 'external') {
        await expectLater(
          fixture.coordinator.prepare(),
          throwsA(same(fixture.failure)),
        );
      }

      final lease = await fixture.coordinator.beginAuthDeparture();
      await fixture.failPreparation(lease);
      final authority = fixture.container.read(hermesAccountAuthorityProvider);
      if (finishResponse != null) {
        await finishResponse();
      } else if (variant == 'terminal-fact') {
        authority.observeTerminalAccount();
      } else if (variant == 'authorization-fact') {
        authority.observeRemoteAuthorizationRejection();
      }
      if (variant != 'external') {
        expect(
          (authority.terminal, authority.authorizationRejected),
          (terminal, !terminal),
          reason: _matrixReason(
            caseId,
            'the supplied account authority fact is recorded',
          ),
        );
      }

      await fixture.container.pump();
      final before = fixture.spontaneousWork;
      lease.release();
      await fixture.container.pump();
      fixture.expectFlat(before, caseId, 'refused release');
      fixture.expectRelease(
        'blocked',
        variant == 'external'
            ? 'no_relay_right'
            : terminal
            ? 'terminal_account'
            : 'authorization_rejected',
        caseId: caseId,
      );

      final deleting = terminal && response;
      expect(
        fixture.container.read(hermesManagementAccessProvider),
        deleting
            ? HermesManagementAccess.accountDeleting
            : HermesManagementAccess.departureFenced,
        reason: _matrixReason(
          caseId,
          'the management projection is closed before any rebuild',
        ),
      );
      await fixture.probeManagement(
        allowed: false,
        caseId: caseId,
        rejection: deleting
            ? HermesManagementRepositoryFailure.accountDeleting
            : HermesManagementRepositoryFailure.departureFenced,
      );
      await fixture.probeRelayRebuild(allowed: false, caseId: caseId);
      await fixture.probePreview(enabled: false, caseId: caseId);
    });
  }
  test('B1-a matrix 04 ordinary commitment keeps the gates', () async {
    const caseId = '04/ordinary';
    final fixture = await _MatrixRelayFixture.start();
    await fixture.control(caseId);

    final lease = await fixture.coordinator.beginAuthDeparture();
    await fixture.closePreview();
    await fixture.coordinator.prepare(lease);
    final before = fixture.spontaneousWork;
    lease.release();
    await fixture.container.pump();
    fixture.expectFlat(before, caseId, 'ordinary commitment');
    expect(
      fixture.releaseEvents,
      isEmpty,
      reason: _matrixReason(
        caseId,
        'ordinary successful preparation emits no release decision',
      ),
    );
    await fixture.probeClosed(caseId);
  });

  for (final holdUntilRelease in [false, true]) {
    final variant = holdUntilRelease ? 'held' : 'newer-success';
    test('B1-a matrix 04 $variant keeps the gates', () async {
      final caseId = '04/$variant';
      final fixture = await _MatrixRelayFixture.start();
      await fixture.control(caseId);

      final registration = holdUntilRelease
          ? fixture.container
                .read(hermesManagementRemoteRepositoryProvider)!
                .beginOperation()
          : null;
      if (registration != null) addTearDown(registration.close);
      expect(await fixture.rebuild(deviceId: null), isNull);
      final lease = await fixture.coordinator.beginAuthDeparture();
      await fixture.failPreparation(lease);

      // Restoring installation readiness replaces the binding on the same
      // account scope. The later work veto must take precedence over rebind.
      await fixture.probeRelayRebuild(allowed: false, caseId: caseId);
      var settled = false;
      final preparation = fixture.coordinator.prepare(lease).then((_) {
        settled = true;
      });
      if (holdUntilRelease) {
        await fixture.container.pump();
        expect(
          settled,
          isFalse,
          reason: 'The admitted operation holds the preparation drain',
        );
      } else {
        await preparation;
      }

      final before = fixture.spontaneousWork;
      lease.release();
      await fixture.container.pump();
      fixture.expectFlat(before, caseId, 'release with newer preparation');
      final reason = holdUntilRelease ? 'work_in_flight' : 'committed';
      fixture.expectRelease('blocked', reason, caseId: caseId);
      await fixture.probeClosed(caseId);

      if (registration != null) {
        final beforeSettlement = fixture.spontaneousWork;
        registration.close();
        await preparation;
        await fixture.container.pump();
        fixture.expectFlat(
          beforeSettlement,
          caseId,
          'settlement after release',
        );
        fixture.expectRelease('blocked', reason, caseId: caseId);
        await fixture.probeClosed(caseId);
      }
    });
  }
  for (final variant in ['same-scope', 'different-scope', 'unbind']) {
    test(
      'B1-a matrix 05 $variant does not inherit the release right',
      () async {
        final caseId = '05/$variant';
        final fixture = await _MatrixRelayFixture.start();
        await fixture.control(caseId);

        expect(await fixture.rebuild(deviceId: null), isNull);
        final lease = await fixture.coordinator.beginAuthDeparture();
        await fixture.failPreparation(lease);
        final partition = fixture.container.read(
          localDataPartitionControllerProvider,
        );
        final formerAuthority = fixture.container.read(
          hermesAccountAuthorityProvider,
        );
        final formerManagement = fixture.container.read(
          hermesManagementRemoteRepositoryProvider,
        )!;
        if (variant == 'unbind') {
          await fixture.setRelayAvailable(false);
          expect(
            fixture.container.read(hermesManagementRemoteRepositoryProvider),
            isNull,
          );
        } else {
          if (variant == 'different-scope') {
            fixture.container.invalidate(hermesAccountAuthorityProvider);
          }
          await fixture.probeRelayRebuild(allowed: false, caseId: caseId);
          expect(
            fixture.container.read(hermesAccountAuthorityProvider),
            variant == 'same-scope'
                ? same(formerAuthority)
                : isNot(same(formerAuthority)),
            reason: 'The successor must use the intended account scope',
          );
        }
        expect(
          fixture.container.read(localDataPartitionControllerProvider),
          same(partition),
        );

        final before = fixture.spontaneousWork;
        lease.release();
        await fixture.container.pump();
        fixture.expectFlat(
          before,
          caseId,
          'release after losing original binding',
        );
        fixture.expectRelease('blocked', 'binding_changed', caseId: caseId);
        if (variant == 'unbind') {
          await fixture.probeManagement(
            allowed: false,
            caseId: caseId,
            repository: formerManagement,
          );
          await fixture.probePreview(enabled: false, caseId: caseId);
          await fixture.setRelayAvailable(true);
        }
        await fixture.probeClosed(caseId);
      },
    );
  }
  for (final hasRight in [true, false]) {
    final variant = hasRight ? 'with-right' : 'without-right';
    test('B1-a matrix 06 absent bridge $variant', () async {
      final caseId = '06/$variant';
      final fixture = await _MatrixRelayFixture.start(withBridge: false);
      await fixture.control(caseId);

      expect(await fixture.rebuild(deviceId: null), isNull);
      if (!hasRight) {
        await expectLater(
          fixture.coordinator.prepare(),
          throwsA(same(fixture.failure)),
        );
      }
      final lease = await fixture.coordinator.beginAuthDeparture();
      await fixture.failPreparation(lease);
      final before = fixture.spontaneousWork;
      lease.release();
      await fixture.container.pump();
      fixture.expectFlat(before, caseId, 'release with no Android bridge');
      fixture.expectRelease(
        hasRight ? 'ok' : 'blocked',
        hasRight ? 'released_relay_only' : 'no_relay_right',
        caseId: caseId,
      );
      await fixture.probeRelayRebuild(allowed: hasRight, caseId: caseId);
      await fixture.probeManagement(allowed: hasRight, caseId: caseId);
      expect(
        (
          fixture.container.read(hermesPreviewRegistrationProvider),
          fixture.container.read(hermesAdmittedPreviewOwnerProvider),
          fixture.preview.nativeCalls,
        ),
        (null, null, 0),
        reason: _matrixReason(
          caseId,
          'no bridge means no registration, owner or native calls',
        ),
      );
    });
  }
  test('B1-a matrix 07 real rearm throws before either gate opens', () async {
    const caseId = '07/management-drain';
    final fixture = await _MatrixRelayFixture.start();
    await fixture.control(caseId);

    final operation = fixture.container
        .read(hermesManagementRemoteRepositoryProvider)!
        .beginOperation();
    addTearDown(operation.close);
    expect(await fixture.rebuild(deviceId: null), isNull);
    final lease = await fixture.coordinator.beginAuthDeparture();
    await fixture.failPreparation(lease);
    final before = fixture.spontaneousWork;
    lease.release();
    await fixture.container.pump();
    fixture.expectFlat(before, caseId, 'throwing release');
    fixture.expectRelease('failed', 'relay_release_threw', caseId: caseId);
    await fixture.probeClosed(caseId);

    operation.close();
    final beforeDuplicate = fixture.spontaneousWork;
    lease.release();
    await fixture.container.pump();
    fixture.expectFlat(beforeDuplicate, caseId, 'duplicate release');
    fixture.expectRelease('failed', 'relay_release_threw', caseId: caseId);
    await fixture.probeClosed(caseId);

    final next = await fixture.coordinator.beginAuthDeparture().timeout(
      const Duration(seconds: 10),
    );
    expect(
      next,
      isNot(same(lease)),
      reason: _matrixReason(caseId, 'a new departure gets a fresh grant'),
    );
    next.release();
    fixture.expectRelease('failed', 'relay_release_threw', caseId: caseId);
  });
  test(
    'a normal start with only the background sync lists the relay-named '
    'Simple agent as startable and hides the saved ghost (chatapp-za5av)',
    () async {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      // Local migration records are readable, so the E2E state is settled.
      SharedPreferences.setMockInitialValues({});
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      addTearDown(db.close);
      // A saved row the relay no longer names, last stored as available.
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: 'ghost-gateway',
              localDeviceId: deviceId,
              availability: const Value(HermesGatewayAvailability.available),
            ),
          );
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(_OwnershipRelay()),
          hermesRelayLocalDeviceIdProvider.overrideWith((_) async => deviceId),
          hermesMessengerRepositoryProvider.overrideWithValue(
            DriftHermesMessengerRepository(db),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWith((ref) => NetworkStatus.online),
          databaseProvider.overrideWithValue(db),
          modelsProvider.overrideWithValue([]),
          // This fake relay predates thread negotiation; new chats need it.
          hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final catalog = container.listen(chatEngineCatalogProvider, (_, _) {});
      addTearDown(catalog.close);
      // Settings → Agents is never opened: only the start-up session runs.
      final session = container.listen(hermesRelaySessionProvider, (_, _) {});
      addTearDown(session.close);
      expect(
        await container.read(hermesRelaySessionProvider.future),
        isNotNull,
      );

      List<String>? menuIds() => container
          .read(availableConversationEnginesProvider)
          .asData
          ?.value
          .where((row) => row.engine is HermesEngine)
          .map((row) => (row.engine as HermesEngine).gatewayId)
          .toList();
      await _eventually(
        () => menuIds() != null && !menuIds()!.contains('ghost-gateway'),
      );
      expect(menuIds(), ['gateway-1']);
      final row = container
          .read(availableConversationEnginesProvider)
          .requireValue
          .singleWhere((row) => row.engine is HermesEngine);
      expect(row.availability, isNot(ConversationListAvailability.unknown));
      expect(row.available, isTrue);
      final agents = (await container.read(
        chatEngineCatalogProvider.future,
      )).agents;
      expect(agents.map((agent) => agent.engine), [row.engine]);
      expect(agents.single.canCreateDraft, isTrue);
      // Hiding is a view: the ghost row itself is untouched.
      expect(
        await (db.select(
          db.hermesGatewayAccounts,
        )..where((t) => t.gatewayId.equals('ghost-gateway'))).getSingleOrNull(),
        isNotNull,
      );
    },
  );
  test(
    'each sync path reports one bounded outcome for the Settings banner: '
    'no session, synchronized from any path, failed (chatapp-za5av)',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(_OwnershipRelay()),
          hermesRelayLocalDeviceIdProvider.overrideWith(
            (_) async => '11111111-1111-4111-8111-111111111111',
          ),
          hermesMessengerRepositoryProvider.overrideWithValue(
            DriftHermesMessengerRepository(db),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWith((ref) => NetworkStatus.online),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      HermesRuntimeSyncStatus? status() =>
          container.read(hermesRuntimeSyncStatusProvider);
      Future<bool> settingsSync() async {
        final operation = container
            .read(hermesManagementRemoteRepositoryProvider)!
            .beginOperation();
        try {
          return await operation.synchronizeRuntime();
        } finally {
          operation.close();
        }
      }

      expect(await settingsSync(), isFalse);
      expect(status(), HermesRuntimeSyncStatus.noSession);

      final subscription = container.listen(
        hermesRelaySessionProvider,
        (_, _) {},
      );
      addTearDown(subscription.close);
      final session = (await container.read(
        hermesRelaySessionProvider.future,
      ))!;
      // The start-up sync alone clears the banner; its applied pass names
      // the relay's agents.
      expect(status(), HermesRuntimeSyncStatus.synchronized);
      expect(container.read(hermesRelayObservationProvider).topology, {
        'gateway-1',
      });

      // A sync from the home shell, push or a background send clears it too.
      container
          .read(hermesRuntimeSyncStatusProvider.notifier)
          .record(HermesRuntimeSyncStatus.failed);
      await session.synchronizeNow();
      expect(status(), HermesRuntimeSyncStatus.synchronized);
      expect(await settingsSync(), isTrue);

      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      expect(await settingsSync(), isFalse);
      expect(status(), HermesRuntimeSyncStatus.failed);
    },
  );
  test(
    'real session advances push revision for same APNs token context changes and fences departed account',
    () async {
      var account = 'account-one';
      final identity = LocalDataIdentity.authenticated(account);
      final database = createTestDatabase();
      final native = _IosTokenPlatform();
      final bridge = HermesIosApnsBridge(platform: native);
      final relay = _OwnershipRelay();
      final session = HermesRelaySession(
        repository: DriftHermesMessengerRepository(database),
        relay: relay,
        identityGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => account,
        ),
      );
      try {
        await session.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          pushTokenSource: HermesIosApnsPushTokenSource(bridge),
        );
        await _eventually(() => relay.observedPushTokens.length == 1);
        for (final environment in ['production', 'sandbox']) {
          native.emit(environment);
          await _eventually(
            () => relay.observedPushTokens.last.environment == environment,
          );
        }
        expect(relay.observedPushTokens.map((token) => token.environment), [
          'sandbox',
          'production',
          'sandbox',
        ]);
        expect(relay.observedPushTokens.map((token) => token.value).toSet(), {
          '0123456789abcdef',
        });
        native.emit('sandbox');
        await Future<void>.delayed(Duration.zero);
        await session.waitForIdle();
        expect(relay.observedPushTokens.length, 3);
        account = 'foreign-account';
        native.emit('production');
        await Future<void>.delayed(Duration.zero);
        await session.waitForIdle();
        expect(relay.observedPushTokens.length, 3);
      } finally {
        relay.releaseFirstSubmit();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        await bridge.dispose();
        await database.close();
      }
    },
  );

  test(
    'iOS selects APNs without creating an Android bridge or requesting permission',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final native = _IosTokenPlatform();
      final bridge = HermesIosApnsBridge(platform: native);
      final container = ProviderContainer(
        overrides: [hermesIosApnsBridgeProvider.overrideWithValue(bridge)],
      );
      try {
        expect(container.read(hermesAndroidFcmBridgeProvider), isNull);
        final source = container.read(hermesPushTokenSourceProvider);
        expect(source, isA<HermesIosApnsPushTokenSource>());
        final token = await source!.currentToken();
        expect(token?.environment, 'sandbox');
        expect(native.calls, ['currentToken']);
      } finally {
        container.dispose();
        await bridge.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test('disabled media controls never initialize the vault or recorder', () {
    final container = ProviderContainer(
      overrides: [
        hermesMediaControlsEnabledProvider.overrideWithValue(false),
        hermesMediaVaultProvider.overrideWith(
          (ref) => throw StateError('Disabled media opened a vault'),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(container.read(hermesMediaPickerProvider), isNull);
    expect(container.read(hermesVoiceRecorderProvider), isNull);
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test('live reconnects park only while the app is paused or detached', () {
    expect(hermesLiveSuspendedFor(AppLifecycleState.paused), isTrue);
    expect(hermesLiveSuspendedFor(AppLifecycleState.detached), isTrue);
    // Desktop minimize reports hidden and keeps its network.
    expect(hermesLiveSuspendedFor(AppLifecycleState.hidden), isFalse);
    expect(hermesLiveSuspendedFor(AppLifecycleState.inactive), isFalse);
    expect(hermesLiveSuspendedFor(AppLifecycleState.resumed), isFalse);
    expect(hermesLiveSuspendedFor(null), isFalse);
  });

  group('provider socket retirement diagnostics', () {
    Future<String?> retirementCause(
      NetworkStatus initial, {
      NetworkStatus? next,
      Future<void> Function(
        ProviderContainer container,
        _OwnershipRelay relay,
        HermesRelaySession session,
      )?
      trigger,
    }) async {
      const userId = 'account-one';
      const privateLabel = 'private-socket-retirement-label';
      final identity = LocalDataIdentity.authenticated(userId);
      var networkStatus = initial;
      final db = createTestDatabase();
      final relay = _OwnershipRelay(channelLabel: privateLabel);
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: DriftHermesMessengerRepository(db),
        relay: relay,
        networkStatus: () => networkStatus,
      );
      if (initial == NetworkStatus.offline) {
        container.read(hermesRelaySendRequestedProvider.notifier).state = true;
      }
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (_, _) {},
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      HermesRelaySession? session;
      HermesRelaySession? successor;
      try {
        session = await container.read(hermesRelaySessionProvider.future);
        expect(session, isNotNull);
        expect(relay.openedGateways, ['gateway-1']);
        if (trigger != null) {
          await trigger(container, relay, session!);
        } else if (next != null) {
          networkStatus = next;
          container.invalidate(networkStatusProvider);
          successor = await container.read(hermesRelaySessionProvider.future);
          if (initial != NetworkStatus.offline &&
              next != NetworkStatus.offline) {
            expect(successor, same(session));
            expect(session!.isActive, isTrue);
            expect(relay.openedGateways, ['gateway-1']);
            expect(
              lines.where((line) => line.contains('operation=socket_retire')),
              isEmpty,
            );
            return null;
          }
          if (next == NetworkStatus.offline) {
            expect(successor, isNull);
          } else {
            expect(successor, isNotNull);
            expect(successor, isNot(same(session)));
          }
        } else {
          container.invalidate(networkStatusProvider);
          expect(
            await container.read(hermesRelaySessionProvider.future),
            same(session),
          );
          if (initial == NetworkStatus.offline) {
            container.read(hermesRelaySendRequestedProvider.notifier).state =
                false;
            expect(
              await container.read(hermesRelaySessionProvider.future),
              isNull,
            );
          } else {
            container.invalidate(hermesRelaySessionProvider);
          }
        }
        expect(session!.isActive, isFalse);
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);

        final retirement = lines.singleWhere(
          (line) => line.contains('operation=socket_retire'),
        );
        expect(retirement, contains('event=api.hermes_live_socket.observed'));
        expect(retirement, isNot(contains('gateway-1')));
        expect(lines.join(), isNot(contains(privateLabel)));
        return retirement
            .split(' ')
            .singleWhere((field) => field.startsWith('cause='));
      } finally {
        AppLogger.instance.clearSessionSink();
        subscription.close();
        container.dispose();
        await successor?.dispose(cause: HermesSocketRetireCause.lifecycle);
        await session?.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      }
    }

    test('provider authorization rejection retires with error', () async {
      for (final statusCode in [401, 403]) {
        expect(
          await retirementCause(
            NetworkStatus.online,
            trigger: (container, relay, session) async {
              relay.gatewayListError = HermesRelayTransportException(
                HermesRelayTransportFailure.remoteRejected,
                statusCode: statusCode,
              );
              await expectLater(session.synchronizeNow(), throwsStateError);
            },
          ),
          'cause=error',
          reason: 'HTTP $statusCode',
        );
      }
    });

    test('management account deletion retires with other', () async {
      expect(
        await retirementCause(
          NetworkStatus.online,
          trigger: (container, relay, session) async {
            relay.enrollmentError = const HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: 409,
              code: HermesRelayErrorCode.accountDeleting,
            );
            final operation = container
                .read(hermesManagementRemoteRepositoryProvider)!
                .beginOperation();
            try {
              await expectLater(
                operation.issueEnrollmentCode(),
                throwsA(same(relay.enrollmentError)),
              );
            } finally {
              operation.close();
            }
          },
        ),
        'cause=other',
      );
    });

    test('push catch-up transport failure retires with error', () async {
      expect(
        await retirementCause(
          NetworkStatus.online,
          trigger: (container, relay, session) async {
            relay.gatewayListError = const HermesRelayTransportException(
              HermesRelayTransportFailure.networkUnavailable,
            );
            // The coordinator turns a throw in this callback into a failure.
            final acknowledged = <HermesPushSignal>[];
            final coordinator = HermesPushCoordinator(
              signalStream: const Stream.empty(),
              loadPendingSignals: () async => [const HermesPushSignal.resync()],
              acknowledgeSignal: (signal) async => acknowledged.add(signal),
              activeSession: () async => HermesPushActiveSession(
                identity: 'account-one',
                generation: 0,
                synchronizeNow: session.synchronizeNow,
                synchronizeThrough: session.synchronizeGatewayThrough,
              ),
              identityIsCurrent: (_, _) => true,
              findConversationId:
                  ({required gatewayId, required channelId}) async {
                    return null;
                  },
              openConversation: (_) {},
              readRelaySession: hermesRelaySessionReader(
                () => true,
                container.read,
              ),
              onFailure: hermesPushFailureHandler(
                isMounted: () => true,
                read: container.read,
              ),
            );
            try {
              await coordinator.start();
              expect(
                container.read(networkStatusProvider),
                NetworkStatus.online,
              );
            } finally {
              await coordinator.dispose();
            }
            expect(acknowledged, isEmpty);
          },
        ),
        'cause=error',
      );
    });

    test('a local push route failure on the current session retires with '
        'error', () async {
      expect(
        await retirementCause(
          NetworkStatus.online,
          trigger: (container, relay, session) async {
            final signals = StreamController<HermesPushSignal>.broadcast();
            final failureDelivered = Completer<void>();
            final origins = <Object?>[];
            final handleFailure = hermesPushFailureHandler(
              isMounted: () => true,
              read: container.read,
            );
            final coordinator = HermesPushCoordinator(
              signalStream: signals.stream,
              loadPendingSignals: () async => [],
              acknowledgeSignal: (_) async {},
              activeSession: () async => null,
              identityIsCurrent: (_, _) => true,
              findConversationId:
                  ({required gatewayId, required channelId}) async => null,
              resolveLocalNavigation: (_) async =>
                  throw StateError('local lookup'),
              openConversation: (_) {},
              retryDelays: const [Duration(hours: 1)],
              readRelaySession: hermesRelaySessionReader(
                () => true,
                container.read,
              ),
              onFailure: (error, stack, origin) {
                origins.add(origin);
                handleFailure(error, stack, origin);
                if (!failureDelivered.isCompleted) failureDelivered.complete();
              },
            );
            try {
              await coordinator.start();
              signals.add(
                const HermesPushSignal.tap(
                  eventType: 'unbound_relay_event',
                  gatewayId: 'gateway-1',
                  channelId: 'channel-1',
                  eventId: 'event-1',
                  cursor: 1,
                ),
              );
              await failureDelivered.future.timeout(const Duration(seconds: 5));
              expect(origins, [same(session)]);
            } finally {
              await coordinator.dispose();
              await signals.close();
            }
          },
        ),
        'cause=error',
      );
    });

    test('a late push lookup failure keeps the replacement socket', () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: DriftHermesMessengerRepository(db),
        relay: relay,
        networkStatus: () => NetworkStatus.online,
      );
      container.listen(hermesRelaySessionProvider, (_, _) {});
      final lookupStarted = Completer<void>();
      final lookup = Completer<int?>();
      final failureDelivered = Completer<void>();
      // The coordinator turns a throw in these callbacks into a failed pass.
      final unexpected = <String>[];
      final handleFailure = hermesPushFailureHandler(
        isMounted: () => true,
        read: container.read,
      );
      final sessions = <HermesRelaySession>[];
      final coordinator = HermesPushCoordinator(
        signalStream: const Stream.empty(),
        loadPendingSignals: () async => [
          const HermesPushSignal.tap(
            eventType: 'unbound_relay_event',
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            eventId: 'event-1',
            cursor: 1,
          ),
        ],
        acknowledgeSignal: (_) async => unexpected.add('ack'),
        activeSession: () async => HermesPushActiveSession(
          identity: userId,
          generation: 0,
          synchronizeNow: sessions.first.synchronizeNow,
          synchronizeThrough: ({required gatewayId, required cursor}) async =>
              true,
        ),
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) {
          // Only the first lookup is late; the retry on the replacement misses.
          if (lookupStarted.isCompleted) return Future<int?>.value();
          lookupStarted.complete();
          return lookup.future;
        },
        openConversation: (_) => unexpected.add('open'),
        retryDelays: const [Duration(hours: 1)],
        readRelaySession: hermesRelaySessionReader(() => true, container.read),
        onFailure: (error, stack, origin) {
          handleFailure(error, stack, origin);
          if (!failureDelivered.isCompleted) failureDelivered.complete();
        },
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      try {
        sessions.add(
          (await container.read(hermesRelaySessionProvider.future))!,
        );
        unawaited(coordinator.start());
        await lookupStarted.future.timeout(const Duration(seconds: 5));

        container.read(hermesRelaySessionRestartProvider)(
          HermesSocketRetireCause.syncCycle,
        );
        final replacement = (await container.read(
          hermesRelaySessionProvider.future,
        ))!;
        sessions.add(replacement);
        expect(replacement, isNot(same(sessions.first)));
        expect(relay.openedGateways, hasLength(2));

        lookup.completeError(StateError('late conversation lookup'));
        await failureDelivered.future.timeout(const Duration(seconds: 5));
        await coordinator.waitForIdle();
        expect(replacement.isActive, isTrue);
        expect(
          await container.read(hermesRelaySessionProvider.future),
          same(replacement),
        );
        expect(relay.openedGateways, hasLength(2));
        expect(
          lines.where((line) => line.contains('operation=socket_retire')),
          [contains('cause=sync_cycle')],
        );
        expect(unexpected, isEmpty);
        // The coordinator's event is the only trace of the fenced failure.
        expect(
          lines,
          contains(
            allOf(
              contains('event=sync.hermes_session.degraded'),
              contains('origin=hermes_push_coordinator'),
              contains('name=handle'),
            ),
          ),
        );
      } finally {
        if (!lookup.isCompleted) lookup.complete(null);
        await coordinator.dispose();
        AppLogger.instance.clearSessionSink();
        container.dispose();
        for (final session in sessions) {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        }
        await db.close();
      }
    });

    for (final recovery in ['push', 'resume']) {
      test('$recovery recovery preserves readiness while refreshing', () async {
        const userId = 'account-one';
        final identity = LocalDataIdentity.authenticated(userId);
        final db = createTestDatabase();
        final relay = _OwnershipRelay();
        final container = _ownershipContainer(
          userId: userId,
          identity: identity,
          guard: SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => userId,
          ),
          repository: DriftHermesMessengerRepository(db),
          relay: relay,
          networkStatus: () => NetworkStatus.online,
        );
        final states = <AsyncValue<HermesRelaySession?>>[];
        final shellReadySessions = <HermesRelaySession>[];
        container.listen(hermesRelaySessionProvider, (_, next) {
          states.add(next);
          // The shell retries pending pushes when this read has a session.
          if (next.asData?.value case final session?) {
            shellReadySessions.add(session);
          }
        });
        final replacementDiscovery = Completer<void>();
        HermesRelaySession? original;
        HermesRelaySession? replacement;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        try {
          original = (await container.read(hermesRelaySessionProvider.future))!;
          expect(
            container.read(hermesReadyInteractiveMessengerProvider),
            same(original),
          );
          // Inspect the actual callback passed from the management repository
          // to its operations. synchronizeRuntime also fails on a disposed
          // session, so its result cannot distinguish absence from a refresh.
          final dynamic management = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          expect(management.currentSession(), same(original));
          states.clear();
          shellReadySessions.clear();
          relay.gatewayListRelease = replacementDiscovery.future;

          const error = SyncOwnershipException(
            SyncOwnershipFailure.identityMismatch,
          );
          if (recovery == 'push') {
            hermesPushFailureHandler(
              isMounted: () => true,
              read: container.read,
            )(error, StackTrace.current, null);
          } else {
            await synchronizeHermesRelayOnResume(
              synchronize: () async => throw error,
              sessionActive: () => original!.isActive,
              isCurrent: () => true,
              invalidateSession: () =>
                  restartHermesRelayAfterFailure(container.read),
            );
          }

          final refreshing = container.read(hermesRelaySessionProvider);
          expect(refreshing.isLoading, isTrue);
          expect(refreshing.asData?.value, same(original));
          expect(shellReadySessions, [original]);
          expect(
            container.read(hermesReadyInteractiveMessengerProvider),
            same(original),
          );
          expect(management.currentSession(), same(original));
          expect(original.isActive, isFalse);

          replacementDiscovery.complete();
          replacement = (await container.read(
            hermesRelaySessionProvider.future,
          ))!;
          expect(replacement, isNot(same(original)));
          expect(shellReadySessions, [original, replacement]);
          expect(
            states.whereType<AsyncLoading<HermesRelaySession?>>(),
            isEmpty,
          );
          expect(
            container.read(hermesReadyInteractiveMessengerProvider),
            same(replacement),
          );
          expect(management.currentSession(), same(replacement));
          expect(
            lines.singleWhere(
              (line) => line.contains('operation=socket_retire'),
            ),
            contains('cause=error'),
          );
        } finally {
          if (!replacementDiscovery.isCompleted) {
            replacementDiscovery.complete();
          }
          AppLogger.instance.clearSessionSink();
          container.dispose();
          await replacement?.dispose(cause: HermesSocketRetireCause.lifecycle);
          await original?.dispose(cause: HermesSocketRetireCause.lifecycle);
          await db.close();
        }
      });
    }

    test('a superseded push lookup failure keeps the replacement', () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: DriftHermesMessengerRepository(db),
        relay: relay,
        networkStatus: () => NetworkStatus.online,
      );
      container.listen(hermesRelaySessionProvider, (_, _) {});
      final signals = StreamController<HermesPushSignal>.broadcast();
      final firstLookupStarted = Completer<void>();
      final firstLookupRelease = Completer<void>();
      final secondTapOpened = Completer<void>();
      final failureDelivered = Completer<void>();
      final handleFailure = hermesPushFailureHandler(
        isMounted: () => true,
        read: container.read,
      );
      final coordinator = HermesPushCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async {},
        activeSession: () async => null,
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) async =>
            null,
        resolveLocalNavigation: (signal) async {
          if (signal.cursor == 1) {
            firstLookupStarted.complete();
            await firstLookupRelease.future;
          }
          return (
            conversationId: signal.cursor,
            desktopAttention: false,
            failureCode: null,
            isCurrent: () => true,
          );
        },
        openConversation: (id) {
          expect(id, 2);
          secondTapOpened.complete();
        },
        readRelaySession: hermesRelaySessionReader(() => true, container.read),
        onFailure: (error, stack, origin) {
          handleFailure(error, stack, origin);
          failureDelivered.complete();
        },
      );
      HermesPushSignal tap(int cursor) => HermesPushSignal.tap(
        eventType: 'unbound_relay_event',
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        eventId: 'event-$cursor',
        cursor: cursor,
      );
      final sessions = <HermesRelaySession>[];
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      try {
        sessions.add(
          (await container.read(hermesRelaySessionProvider.future))!,
        );
        await coordinator.start();
        signals.add(tap(1));
        await firstLookupStarted.future.timeout(const Duration(seconds: 5));
        signals.add(tap(2));
        await secondTapOpened.future.timeout(const Duration(seconds: 5));

        container.read(hermesRelaySessionRestartProvider)(
          HermesSocketRetireCause.syncCycle,
        );
        final replacement = (await container.read(
          hermesRelaySessionProvider.future,
        ))!;
        sessions.add(replacement);
        expect(replacement, isNot(same(sessions.first)));
        expect(replacement.isActive, isTrue);
        expect(relay.openedGateways, hasLength(2));

        firstLookupRelease.completeError(StateError('late local lookup'));
        await failureDelivered.future.timeout(const Duration(seconds: 5));
        expect(replacement.isActive, isTrue);
        sessions.add(
          (await container.read(hermesRelaySessionProvider.future))!,
        );
        expect(sessions.last, same(replacement));
        expect(relay.openedGateways, hasLength(2));
        final retirements = lines.where(
          (line) => line.contains('operation=socket_retire'),
        );
        expect(retirements, [contains('cause=sync_cycle')]);
        // The coordinator's event is the only trace of the fenced failure.
        expect(
          lines,
          contains(
            allOf(
              contains('event=api.hermes_notification_lookup.degraded'),
              contains('origin=hermes_push_coordinator'),
              contains('name=local_route'),
            ),
          ),
        );
      } finally {
        if (!firstLookupRelease.isCompleted) firstLookupRelease.complete();
        await coordinator.dispose();
        await signals.close();
        AppLogger.instance.clearSessionSink();
        container.dispose();
        for (final session in sessions) {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        }
        await db.close();
      }
    });

    test('a push lookup failure during the replacement build restarts '
        'nothing', () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: DriftHermesMessengerRepository(db),
        relay: relay,
        networkStatus: () => NetworkStatus.online,
      );
      container.listen(hermesRelaySessionProvider, (_, _) {});
      final signals = StreamController<HermesPushSignal>.broadcast();
      final lookupStarted = Completer<void>();
      final lookupRelease = Completer<void>();
      final replacementDiscovery = Completer<void>();
      final failureDelivered = Completer<void>();
      final failures =
          <({Object? origin, AsyncValue<HermesRelaySession?> state})>[];
      final handleFailure = hermesPushFailureHandler(
        isMounted: () => true,
        read: container.read,
      );
      final coordinator = HermesPushCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async {},
        activeSession: () async => null,
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) async =>
            null,
        resolveLocalNavigation: (_) async {
          if (!lookupStarted.isCompleted) lookupStarted.complete();
          await lookupRelease.future;
          return null;
        },
        openConversation: (_) {},
        retryDelays: const [Duration(hours: 1)],
        readRelaySession: hermesRelaySessionReader(() => true, container.read),
        onFailure: (error, stack, origin) {
          failures.add((
            origin: origin,
            state: container.read(hermesRelaySessionProvider),
          ));
          handleFailure(error, stack, origin);
          if (!failureDelivered.isCompleted) failureDelivered.complete();
        },
      );
      final sessions = <HermesRelaySession>[];
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      try {
        final original = (await container.read(
          hermesRelaySessionProvider.future,
        ))!;
        sessions.add(original);
        // The reader names the published session, and none once unmounted.
        expect(
          hermesRelaySessionReader(() => true, container.read)(),
          same(original),
        );
        expect(hermesRelaySessionReader(() => false, container.read)(), isNull);
        await coordinator.start();
        signals.add(
          const HermesPushSignal.tap(
            eventType: 'unbound_relay_event',
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            eventId: 'event-1',
            cursor: 1,
          ),
        );
        await lookupStarted.future.timeout(const Duration(seconds: 5));

        // The replacement holds in gateway discovery, so the provider stays in
        // its reload: AsyncLoading that still carries the original session.
        final reloading = Completer<void>();
        container.listen(hermesRelaySessionProvider, (_, next) {
          if (next is AsyncLoading<HermesRelaySession?> &&
              !reloading.isCompleted) {
            reloading.complete();
          }
        });
        final discoveryEntered = Completer<void>();
        relay.gatewayListEntered = discoveryEntered;
        relay.gatewayListRelease = replacementDiscovery.future;
        container.read(hermesRelaySessionRestartProvider)(
          HermesSocketRetireCause.syncCycle,
        );
        await reloading.future.timeout(const Duration(seconds: 5));
        // A reload publishes no session (the handler's view), so work that
        // starts now would report no origin.
        expect(hermesRelaySessionReader(() => true, container.read)(), isNull);
        // Fail the lookup only once the replacement waits in discovery, so a
        // wrongful restart would rebuild and call discovery a third time.
        await discoveryEntered.future.timeout(const Duration(seconds: 5));

        lookupRelease.completeError(StateError('late local lookup'));
        await failureDelivered.future.timeout(const Duration(seconds: 5));
        final failure = failures.single;
        expect(failure.origin, same(original));
        expect(failure.state, isA<AsyncLoading<HermesRelaySession?>>());
        expect(failure.state.value, same(original));
        // The coordinator's event is the only trace of this failure.
        expect(
          lines,
          contains(
            allOf(
              contains('event=api.hermes_notification_lookup.degraded'),
              contains('origin=hermes_push_coordinator'),
              contains('name=local_route'),
            ),
          ),
        );

        replacementDiscovery.complete();
        final replacement = (await container.read(
          hermesRelaySessionProvider.future,
        ))!;
        sessions.add(replacement);
        expect(replacement, isNot(same(original)));
        expect(replacement.isActive, isTrue);
        expect(relay.listGatewayCalls, 2);
        expect(relay.openedGateways, hasLength(2));
        expect(
          lines.where((line) => line.contains('operation=socket_retire')),
          [contains('cause=sync_cycle')],
        );
      } finally {
        if (!lookupRelease.isCompleted) lookupRelease.complete();
        if (!replacementDiscovery.isCompleted) replacementDiscovery.complete();
        await coordinator.dispose();
        await signals.close();
        AppLogger.instance.clearSessionSink();
        container.dispose();
        for (final session in sessions) {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        }
        await db.close();
      }
    });

    test('only offline boundary transitions retire the live socket', () async {
      for (final initial in NetworkStatus.values) {
        for (final next in NetworkStatus.values) {
          if (initial == next) continue;
          expect(
            await retirementCause(initial, next: next),
            initial == NetworkStatus.offline || next == NetworkStatus.offline
                ? 'cause=network_change'
                : isNull,
            reason: '${initial.name} to ${next.name}',
          );
        }
      }
    });

    test('provider retirement with a stable network logs lifecycle', () async {
      for (final status in NetworkStatus.values) {
        expect(
          await retirementCause(status),
          'cause=lifecycle',
          reason: status.name,
        );
      }
    });
  });

  test('media is on for production Android and opt-in only for staging', () {
    for (final requested in [false, true]) {
      for (final store in [false, true]) {
        for (final environment in ['off', 'production', 'staging', 'unknown']) {
          for (final url in [
            '',
            DeploymentFixtures.internalStagingHermesRelayOrigin,
            DeploymentFixtures.publicProductionHermesRelayOrigin,
            'https://wrong.test',
          ]) {
            final expected = switch (environment) {
              // A public production build carries no URL define; any URL it
              // does carry must be exactly the production origin.
              'production' =>
                url.isEmpty ||
                    url == DeploymentFixtures.publicProductionHermesRelayOrigin,
              'staging' =>
                requested &&
                    !store &&
                    url == DeploymentFixtures.internalStagingHermesRelayOrigin,
              _ => false,
            };
            expect(
              _mediaAllowed(
                stagingRequested: requested,
                android: true,
                environment: environment,
                relayUrl: url,
                storeBuild: store,
              ),
              expected,
              reason: '$environment store=$store requested=$requested "$url"',
            );
            // Desktop and iOS transfer paths are not device-qualified yet.
            expect(
              _mediaAllowed(
                stagingRequested: requested,
                android: false,
                environment: environment,
                relayUrl: url,
                storeBuild: store,
              ),
              isFalse,
            );
          }
        }
      }
    }
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(hermesMediaEnabledProvider), isFalse);
  });

  test(
    'messenger rich recovery and management views share one owner',
    () async {
      final database = createTestDatabase();
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(database)],
      );
      addTearDown(() async {
        container.dispose();
        await database.close();
      });

      final messenger = container.read(hermesMessengerRepositoryProvider);
      expect(
        container.read(hermesRichMessengerRepositoryProvider),
        same(messenger),
      );
      expect(container.read(hermesRecoveryRepositoryProvider), same(messenger));
      expect(
        container.read(hermesManagementCacheRepositoryProvider),
        same(messenger),
      );
    },
  );

  test(
    'off profile disables client and session without touching auth',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(hermesRelayBaseUriProvider), isNull);
      expect(container.read(hermesRelayClientProvider), isNull);
      expect(await container.read(hermesRelaySessionProvider.future), isNull);
    },
  );

  test(
    'interaction facade does not await a pending session provider',
    () async {
      final startup = Completer<HermesRelaySession?>();
      final container = ProviderContainer(
        overrides: [
          hermesRelaySessionProvider.overrideWith((ref) => startup.future),
        ],
      );
      final sessionSubscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(() async {
        if (!startup.isCompleted) startup.complete(null);
        sessionSubscription.close();
        container.dispose();
      });
      await Future<void>.delayed(Duration.zero);

      final interactions = container.read(hermesRelayInteractionsProvider);
      final answer = await interactions
          .answerPrompt(promptLocalMessageId: 1, optionId: 'once')
          .timeout(const Duration(seconds: 1));
      final stop = await interactions
          .requestLiveStop(conversationId: 1)
          .timeout(const Duration(seconds: 1));

      expect(answer.state, HermesPromptAnswerActionState.notAttempted);
      expect(answer.answerId, isNull);
      expect(stop.state, HermesLiveStopState.unavailable);
    },
  );

  test('account departure waits for an admitted Stop transport', () async {
    const userId = 'account-one';
    const deviceId = '11111111-1111-4111-8111-111111111111';
    final identity = LocalDataIdentity.authenticated(userId);
    final database = createTestDatabase();
    final adapter = _TerminalRelayAdapter(
      'account_deleting',
      holdAcceptedAction: true,
      controls: true,
    );
    final dio = Dio()..httpClientAdapter = adapter;
    final relay = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: _AlwaysFreshRelayAuth(),
      socketConnector: _TerminalSocketConnector(),
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        supabaseReadyProvider.overrideWithValue(true),
        hermesBindingMigrationRegistryProvider.overrideWithValue(null),
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://relay.example.test'),
        ),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData(deviceId),
        ),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => userId,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final sessionSubscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    HermesRelaySession? session;
    try {
      session = await container.read(hermesRelaySessionProvider.future);
      await session!.waitForIdle();
      final channel = await database
          .select(database.hermesChannelBindings)
          .getSingle();
      final beforeMessages = await database.select(database.messages).get();
      final beforeOutbox = await database
          .select(database.hermesOutboxItems)
          .get();

      final stopping = container
          .read(hermesRelayInteractionsProvider)
          .requestLiveStop(conversationId: channel.conversationId);
      await adapter.actionStarted.future;
      var departurePrepared = false;
      final preparation = container
          .read(authDepartureCoordinatorProvider)
          .prepareReversible()
          .then((value) {
            departurePrepared = true;
            return value;
          });
      await Future<void>.delayed(Duration.zero);
      expect(departurePrepared, isFalse);

      adapter.releaseAction();
      expect((await stopping).state, HermesLiveStopState.requested);
      final resume = await preparation.timeout(const Duration(seconds: 1));
      expect(await database.select(database.messages).get(), beforeMessages);
      expect(
        await database.select(database.hermesOutboxItems).get(),
        beforeOutbox,
      );
      expect(adapter.submitActionCalls, 1);
      await resume!.resume();
    } finally {
      adapter.releaseAction();
      if (session != null) {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      }
      sessionSubscription.close();
      container.dispose();
      dio.close(force: true);
      await database.close();
    }
  });

  test(
    'account replacement waits for admitted acceptance reconciliation',
    () async {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      final identity = LocalDataIdentity.authenticated(userId);
      final interceptor = _HeldPromptAcceptanceUpdateInterceptor();
      final database = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(interceptor),
      );
      final adapter = _TerminalRelayAdapter('account_deleting', controls: true);
      final socketConnector = _TerminalSocketConnector();
      final dio = Dio()..httpClientAdapter = adapter;
      final relay = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _AlwaysFreshRelayAuth(),
        socketConnector: socketConnector,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(deviceId),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final sessionSubscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      HermesRelaySession? session;
      try {
        session = await container
            .read(hermesRelaySessionProvider.future)
            .timeout(const Duration(seconds: 5));
        await session!.waitForIdle().timeout(const Duration(seconds: 5));
        final repository = container.read(hermesMessengerRepositoryProvider);
        final messageId = await _seedProviderPrompt(repository, database);

        final promptMessage = await (database.select(
          database.messages,
        )..where((row) => row.id.equals(messageId))).getSingle();
        final foreground = await prepareHermesSend(
          container,
          promptMessage.conversationId,
          callerIsCurrent: () => true,
        );
        final answering = foreground.dispatch(
          () => container
              .read(hermesRelayInteractionsProvider)
              .answerPrompt(promptLocalMessageId: messageId, optionId: 'once'),
        );
        await _eventually(() => adapter.submitActionCalls == 1);
        await interceptor.entered(1).future.timeout(const Duration(seconds: 1));
        var departurePrepared = false;
        final preparation = container
            .read(authDepartureCoordinatorProvider)
            .prepareReversible()
            .then((value) {
              departurePrepared = true;
              return value;
            });
        await _eventually(() => socketConnector.closedSocketCount == 1);
        expect(departurePrepared, isFalse);

        interceptor.release(1);
        await interceptor
            .entered(2)
            .future
            .timeout(const Duration(milliseconds: 100));
        expect(departurePrepared, isFalse);

        container.invalidate(hermesRelaySessionProvider);
        var replacementSettled = false;
        final fencedReplacement = container
            .read(hermesRelaySessionProvider.future)
            .then((value) {
              replacementSettled = true;
              return value;
            });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(replacementSettled, isFalse);

        interceptor.release(2);
        final result = await answering.timeout(const Duration(seconds: 1));
        expect(result.state, HermesPromptAnswerActionState.submitted);
        expect(adapter.submitActionCalls, 1);
        expect(await fencedReplacement, equals(null));
        final resume = await preparation.timeout(const Duration(seconds: 1));
        await resume!.resume();
        final successor = await container.read(
          hermesRelaySessionProvider.future,
        );
        expect(successor, isNotNull);
        expect(successor, isNot(same(session)));
        expect(
          (await database
                  .select(database.hermesMessagePromptStates)
                  .getSingle())
              .pendingAnswerId,
          equals(null),
        );
      } finally {
        interceptor.release(1);
        interceptor.release(2);
        if (session != null) {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        }
        sessionSubscription.close();
        container.dispose();
        dio.close(force: true);
        await database.close();
      }
    },
  );

  test('management shared fences reject a fresh Stop before HTTP', () async {
    const cases = [
      (name: 'terminal', statusCode: null),
      (name: 'HTTP 401', statusCode: 401),
      (name: 'HTTP 403', statusCode: 403),
    ];
    for (final testCase in cases) {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      final identity = LocalDataIdentity.authenticated(userId);
      final authority = HermesAccountAuthority();
      final database = createTestDatabase();
      final adapter = _TerminalRelayAdapter(
        'account_deleting',
        createStatusCode: testCase.statusCode,
        controls: true,
      );
      final dio = Dio()..httpClientAdapter = adapter;
      final relay = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _AlwaysFreshRelayAuth(),
        socketConnector: _TerminalSocketConnector(),
      );
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(deviceId),
          ),
          syncIdentityGuardProvider.overrideWithValue(guard),
          hermesAccountAuthorityProvider.overrideWithValue(authority),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final repository = container.read(hermesMessengerRepositoryProvider);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        accountAuthority: authority,
      );
      HermesManagementRemoteOperation? operation;
      try {
        await session.start(localDeviceId: deviceId);
        await session.waitForIdle();
        final channel = await database
            .select(database.hermesChannelBindings)
            .getSingle();
        operation = container
            .read(hermesManagementRemoteRepositoryProvider)!
            .beginOperation();

        if (testCase.statusCode == null) {
          await expectLater(
            operation.issueEnrollmentCode(),
            throwsA(
              isA<HermesRelayTransportException>().having(
                (error) => error.code,
                'code',
                HermesRelayErrorCode.accountDeleting,
              ),
            ),
          );
        } else {
          final creation = operation.createChannel(
            gatewayId: 'gateway-one',
            displayName: 'Fence Stop',
          );
          await adapter.createStarted.future;
          adapter.releaseCreate();
          await expectLater(
            creation,
            throwsA(
              isA<HermesRelayTransportException>().having(
                (error) => error.statusCode,
                'statusCode',
                testCase.statusCode,
              ),
            ),
          );
        }

        final result = await session.requestLiveStop(
          conversationId: channel.conversationId,
        );

        expect(
          result.state,
          HermesLiveStopState.unavailable,
          reason: testCase.name,
        );
        expect(result.clientActionId, equals(null), reason: testCase.name);
        expect(adapter.submitActionCalls, 0, reason: testCase.name);
      } finally {
        adapter.releaseCreate();
        operation?.close();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        container.dispose();
        dio.close(force: true);
        await database.close();
      }
    }
  });

  test('base URI configuration rejects plaintext non-loopback relays', () {
    expect(
      hermesRelayBaseUriFromConfiguration('http://relay.example.test'),
      isNull,
    );
    expect(
      hermesRelayBaseUriFromConfiguration('http://localhost:8787'),
      Uri.parse('http://localhost:8787'),
    );
    expect(
      hermesRelayBaseUriFromConfiguration('https://relay.example.test'),
      Uri.parse('https://relay.example.test'),
    );
  });

  test('strict runtime configuration accepts only exact staging', () {
    expect(
      _relayUri(
        environment: 'staging',
        relayUrl: DeploymentFixtures.internalStagingHermesRelayOrigin,
        storeBuild: false,
      ),
      Uri.parse(DeploymentFixtures.internalStagingHermesRelayOrigin),
    );
  });

  test(
    'production resolves the pinned origin with or without a URL define',
    () {
      for (final storeBuild in [true, false]) {
        for (final relayUrl in [
          '',
          DeploymentFixtures.publicProductionHermesRelayOrigin,
        ]) {
          expect(
            _relayUri(
              environment: 'production',
              relayUrl: relayUrl,
              storeBuild: storeBuild,
            ),
            Uri.parse(DeploymentFixtures.publicProductionHermesRelayOrigin),
            reason: 'storeBuild=$storeBuild relayUrl="$relayUrl"',
          );
        }
      }
    },
  );

  test('strict runtime configuration fails closed for every mismatch', () {
    final rejected = <({String environment, String relayUrl, bool storeBuild})>[
      (
        environment: 'off',
        relayUrl: DeploymentFixtures.internalStagingHermesRelayOrigin,
        storeBuild: false,
      ),
      (environment: 'off ', relayUrl: '', storeBuild: false),
      (environment: 'custom', relayUrl: '', storeBuild: false),
      (environment: 'staging', relayUrl: '', storeBuild: false),
      (
        environment: 'staging',
        relayUrl: 'https://relay.example.test',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl: '$DeploymentFixtures.internalStagingHermesRelayOrigin/',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl: '$DeploymentFixtures.internalStagingHermesRelayOrigin/path',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl:
            '$DeploymentFixtures.internalStagingHermesRelayOrigin?query=value',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl:
            '$DeploymentFixtures.internalStagingHermesRelayOrigin#fragment',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl:
            'https://user@unboundchat-hermes-relay-staging.'
            'm-example.workers.dev',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl: ' $DeploymentFixtures.internalStagingHermesRelayOrigin',
        storeBuild: false,
      ),
      (
        environment: 'staging',
        relayUrl: DeploymentFixtures.internalStagingHermesRelayOrigin,
        storeBuild: true,
      ),
      (
        environment: 'production',
        relayUrl: DeploymentFixtures.internalStagingHermesRelayOrigin,
        storeBuild: false,
      ),
      (
        environment: 'production',
        relayUrl: '$DeploymentFixtures.publicProductionHermesRelayOrigin/',
        storeBuild: true,
      ),
    ];

    for (final testCase in rejected) {
      expect(
        _relayUri(
          environment: testCase.environment,
          relayUrl: testCase.relayUrl,
          storeBuild: testCase.storeBuild,
        ),
        isNull,
        reason:
            '${testCase.environment}/${testCase.storeBuild}/'
            '${testCase.relayUrl}',
      );
    }
  });

  test(
    'local relay device id comes from the nonportable install marker',
    () async {
      final container = ProviderContainer(
        overrides: [
          hermesInstallationIdentityServiceProvider.overrideWithValue(
            InstallationIdentityService(
              store: _InstallStore('11111111111141118111111111111111'),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(
        await container.read(hermesRelayLocalDeviceIdProvider.future),
        '11111111-1111-4111-8111-111111111111',
      );
      expect(
        container.read(hermesPushTokenSourceProvider),
        isA<HermesAndroidFcmPushTokenSource>(),
      );
    },
  );

  test('startup network failure retries without a dependency change', () async {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final guard = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => userId,
    );
    final relay = _StartupRelay();
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        syncIdentityGuardProvider.overrideWithValue(guard),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        hermesRelayStartupRetryDelaysProvider.overrideWithValue(const [
          Duration.zero,
        ]),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    final session = await container.read(hermesRelaySessionProvider.future);

    expect(session, isNotNull);
    expect(relay.listGatewayCalls, 2);
  });

  test('startup Retry-After floors local backoff', () async {
    final retries = <Map<String, Object?>?>[];
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (name == 'sync.hermes_session.degraded' &&
          data?['name'] == 'startup_retry') {
        retries.add(data);
      }
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final guard = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => userId,
    );
    final relay = _StartupRelay(
      failFirstNetwork: false,
      failures: [
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 429,
          retryAfter: Duration(seconds: 1),
        ),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        syncIdentityGuardProvider.overrideWithValue(guard),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        hermesRelayStartupRetryDelaysProvider.overrideWithValue(const [
          Duration.zero,
        ]),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    final startup = container.read(hermesRelaySessionProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(relay.listGatewayCalls, 1);
    expect(await startup.timeout(const Duration(seconds: 3)), isNotNull);
    expect(relay.listGatewayCalls, 2);
    expect(retries, hasLength(1));
    expect(retries.single?['retryAfterMs'], '1000');
    expect(retries.single?['retryDelayMs'], '1000');
    expect(retries.single?['errorCode'], 'provider_rate_limited');
  });

  test('terminal relay rejection does not retry forever', () async {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final guard = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => userId,
    );
    final relay = _StartupRelay(
      failure: const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 400,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        syncIdentityGuardProvider.overrideWithValue(guard),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        hermesRelayStartupRetryDelaysProvider.overrideWithValue(const [
          Duration.zero,
        ]),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);

    await expectLater(
      container.read(hermesRelaySessionProvider.future),
      throwsA(
        isA<HermesRelayTransportException>().having(
          (error) => error.statusCode,
          'statusCode',
          400,
        ),
      ),
    );
    expect(relay.listGatewayCalls, 1);
  });

  test('transient local auth refresh failure retries in place', () async {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final guard = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => userId,
    );
    final relay = _StartupRelay(
      failures: [
        const HermesRelayTransportException(
          HermesRelayTransportFailure.unauthenticated,
        ),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        syncIdentityGuardProvider.overrideWithValue(guard),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        hermesRelayStartupRetryDelaysProvider.overrideWithValue(const [
          Duration.zero,
        ]),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    final session = await container.read(hermesRelaySessionProvider.future);

    expect(session, isNotNull);
    expect(relay.listGatewayCalls, 2);
  });

  test('startup HTTP 401 fences Hermes without signing out Supabase', () async {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final relay = _StartupRelay(
      failFirstNetwork: false,
      failure: const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => userId,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    await _eventually(() => relay.listGatewayCalls == 1);
    await Future<void>.delayed(Duration.zero);
    expect(await container.read(hermesRelaySessionProvider.future), isNull);
    expect(container.read(currentUserProvider)?.id, userId);
    expect(relay.listGatewayCalls, 1);
  });

  test(
    'U27 offline departure completes without querying revoked topology',
    () async {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      final identity = LocalDataIdentity.authenticated(userId);
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      );
      final relay = _StartupRelay(
        failFirstNetwork: false,
        failures: [
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 404,
            requestStage: HermesRelayRequestStage.topology,
          ),
        ],
        gateways: const [
          HermesRelayGateway(gatewayId: 'gateway-1', active: true),
        ],
      );
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(deviceId),
          ),
          hermesMessengerRepositoryProvider.overrideWithValue(
            _EmptyRepository(),
          ),
          syncIdentityGuardProvider.overrideWithValue(guard),
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      expect(await container.read(hermesRelaySessionProvider.future), isNull);

      await container.read(authDepartureCoordinatorProvider).prepare();
      expect(relay.listGatewayCalls, 0);
      expect(relay.deletedPushTokens, isEmpty);
    },
  );

  test('departure waits for a pending local device id', () async {
    const userId = 'account-one';
    const deviceId = '11111111-1111-4111-8111-111111111111';
    final identity = LocalDataIdentity.authenticated(userId);
    final guard = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => userId,
    );
    final deviceReadStarted = Completer<void>();
    final deviceIdResult = Completer<String?>();
    final relay = _StartupRelay(
      failFirstNetwork: false,
      gateways: const [
        HermesRelayGateway(gatewayId: 'gateway-1', active: true),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWith((ref) {
          deviceReadStarted.complete();
          return deviceIdResult.future;
        }),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        syncIdentityGuardProvider.overrideWithValue(guard),
        networkStatusProvider.overrideWithValue(NetworkStatus.offline),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    final startup = container.read(hermesRelaySessionProvider.future);
    await deviceReadStarted.future;
    final departure = container
        .read(authDepartureCoordinatorProvider)
        .prepare();
    var departureFinished = false;
    unawaited(departure.then((_) => departureFinished = true));
    await Future<void>.delayed(Duration.zero);

    expect(departureFinished, isFalse);
    expect(relay.listGatewayCalls, 0);

    deviceIdResult.complete(deviceId);
    await departure;
    expect(await startup, isNull);
    expect(relay.deletedPushTokens, isEmpty);
  });

  test(
    'missing local device id blocks departure instead of skipping it',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      );
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(
            _StartupRelay(failFirstNetwork: false),
          ),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(null),
          ),
          hermesMessengerRepositoryProvider.overrideWithValue(
            _EmptyRepository(),
          ),
          syncIdentityGuardProvider.overrideWithValue(guard),
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      expect(await container.read(hermesRelaySessionProvider.future), isNull);
      await expectLater(
        container.read(authDepartureCoordinatorProvider).prepare(),
        throwsStateError,
      );
    },
  );

  test(
    'missing local device id blocks enrollment before a relay request',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final database = createTestDatabase();
      final adapter = _TerminalRelayAdapter('account_deleted');
      final dio = Dio()..httpClientAdapter = adapter;
      final relay = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _AlwaysFreshRelayAuth(),
        socketConnector: _TerminalSocketConnector(),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(null),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      try {
        final repository = container.read(
          hermesManagementRemoteRepositoryProvider,
        )!;
        final operation = repository.beginOperation();

        await expectLater(
          operation.issueEnrollmentCode(),
          throwsA(
            isA<HermesManagementRepositoryException>().having(
              (error) => error.failure,
              'failure',
              HermesManagementRepositoryFailure.runtimeUnavailable,
            ),
          ),
        );
        operation.close();

        expect(adapter.requests, isEmpty);
      } finally {
        container.dispose();
        dio.close(force: true);
        await database.close();
      }
    },
  );

  test('departure racing startup prevents a later push token PUT', () async {
    const userId = 'account-one';
    const deviceId = '11111111-1111-4111-8111-111111111111';
    final identity = LocalDataIdentity.authenticated(userId);
    final guard = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => userId,
    );
    final startupListStarted = Completer<void>();
    final allowStartupList = Completer<void>();
    final relay = _StartupRelay(
      failFirstNetwork: false,
      gateways: const [
        HermesRelayGateway(gatewayId: 'gateway-1', active: true),
      ],
      firstListStarted: startupListStarted,
      firstListRelease: allowStartupList,
    );
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData(deviceId),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        hermesPushTokenSourceProvider.overrideWithValue(
          _StaticPushTokenSource(),
        ),
        syncIdentityGuardProvider.overrideWithValue(guard),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    final startup = container.read(hermesRelaySessionProvider.future);
    await startupListStarted.future;
    final departure = container
        .read(authDepartureCoordinatorProvider)
        .prepare();

    expect(relay.deletedPushTokens, isEmpty);
    allowStartupList.complete();
    await departure;

    expect(await startup, isNull);
    expect(relay.deletedPushTokens, isEmpty);
    expect(relay.putPushTokens, isEmpty);
  });

  test('queued sign-out fences a relay binding created afterward', () async {
    const userId = 'account-two';
    final identity = LocalDataIdentity.authenticated(userId);
    final relay = _StartupRelay(failFirstNetwork: false);
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('22222222-2222-4222-8222-222222222222'),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(_EmptyRepository()),
        hermesPushTokenSourceProvider.overrideWithValue(
          _StaticPushTokenSource(),
        ),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => userId,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final coordinator = container.read(authDepartureCoordinatorProvider);
    final replacement = coordinator.tryBeginAccountReplacement();
    final waitingDeparture = coordinator.beginAuthDeparture();
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    expect(await container.read(hermesRelaySessionProvider.future), isNull);
    expect(relay.listGatewayCalls, 0);
    expect(relay.putPushTokens, isEmpty);

    replacement!.release();
    final departure = await waitingDeparture;
    departure.release();
  });

  test(
    'completed departure fence survives an offline-to-online rebuild',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      );
      var networkStatus = NetworkStatus.offline;
      var deviceIdReads = 0;
      final relay = _StartupRelay(
        failFirstNetwork: false,
        failures: [StateError('relay unavailable')],
      );
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWith((ref) async {
            deviceIdReads++;
            return '11111111-1111-4111-8111-111111111111';
          }),
          hermesMessengerRepositoryProvider.overrideWithValue(
            _EmptyRepository(),
          ),
          syncIdentityGuardProvider.overrideWithValue(guard),
          networkStatusProvider.overrideWith((ref) => networkStatus),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      expect(await container.read(hermesRelaySessionProvider.future), isNull);

      await container.read(authDepartureCoordinatorProvider).prepare();
      container.invalidate(hermesRelayLocalDeviceIdProvider);
      networkStatus = NetworkStatus.online;
      container.invalidate(networkStatusProvider);
      container.invalidate(hermesRelaySessionProvider);

      expect(await container.read(hermesRelaySessionProvider.future), isNull);
      expect(deviceIdReads, 2);
      expect(relay.listGatewayCalls, 0);
      expect(relay.putPushTokens, isEmpty);
    },
  );

  group('relay restart after E2E gateway discovery', () {
    for (final statusCode in [401, 403, null]) {
      final trigger = statusCode == null
          ? 'departure rearm'
          : 'HTTP $statusCode';
      for (final discovery in ['pending', 'failed', 'succeeded']) {
        test('$trigger with $discovery discovery', () async {
          const userId = 'account-one';
          final identity = LocalDataIdentity.authenticated(userId);
          final db = createTestDatabase();
          final relay = _OwnershipRelay();
          final gateways = Completer<Map<String, dynamic>>();
          final observer = _RelaySessionObserver();
          final container = ProviderContainer(
            observers: [observer],
            overrides: [
              databaseProvider.overrideWithValue(db),
              currentUserProvider.overrideWithValue(_user(userId)),
              hermesRelayClientProvider.overrideWithValue(relay),
              hermesRelayLocalDeviceIdProvider.overrideWithValue(
                const AsyncData('11111111-1111-4111-8111-111111111111'),
              ),
              hermesMessengerRepositoryProvider.overrideWithValue(
                DriftHermesMessengerRepository(db),
              ),
              syncIdentityGuardProvider.overrideWithValue(
                SyncIdentityGuard(
                  identity: identity,
                  currentSupabaseUserId: () => userId,
                ),
              ),
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
              hermesE2eGatewaysProvider.overrideWith((_) => gateways.future),
            ],
          );
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identity);
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          final sessions = <HermesRelaySession>[];
          try {
            final management = container.read(
              hermesManagementRemoteRepositoryProvider,
            )!;
            // Initialize the departure binding independently of live startup.
            final warmup = management.beginOperation();
            try {
              await warmup.issueEnrollmentCode();
            } finally {
              warmup.close();
            }

            container.listen(hermesRelaySessionProvider, (_, _) {});
            final initial = container.read(hermesRelaySessionProvider.future);
            if (discovery == 'failed') {
              final failure = StateError('protected discovery failed');
              final rejected = expectLater(initial, throwsA(same(failure)));
              gateways.completeError(failure);
              await rejected;
            } else if (discovery == 'succeeded') {
              gateways.complete({});
              sessions.add((await initial)!);
              expect(relay.openedGateways, hasLength(1));
            }
            final disposals = observer.disposals;

            if (statusCode == null) {
              final departure = await container
                  .read(authDepartureCoordinatorProvider)
                  .prepareReversible();
              expect(observer.disposals, disposals);
              await departure!.resume();
            } else {
              relay.enrollmentError = HermesRelayTransportException(
                HermesRelayTransportFailure.remoteRejected,
                statusCode: statusCode,
              );
              final operation = management.beginOperation();
              try {
                await expectLater(
                  operation.issueEnrollmentCode(),
                  throwsA(same(relay.enrollmentError)),
                );
              } finally {
                operation.close();
              }
              expect(
                lines,
                contains(
                  allOf(
                    contains('reason=account_authority_recorded'),
                    contains('httpStatus=$statusCode'),
                  ),
                ),
              );
            }

            await container.pump();
            final retirements = lines.where(
              (line) => line.contains('operation=socket_retire'),
            );
            if (discovery != 'succeeded') {
              expect(
                observer.disposals,
                disposals,
                reason:
                    'the session must keep its build until discovery succeeds',
              );
              expect(retirements, isEmpty);
              expect(relay.openedGateways, isEmpty);
              return;
            }

            expect(observer.disposals, greaterThan(disposals));
            final replacement = await container.read(
              hermesRelaySessionProvider.future,
            );
            expect(sessions.single.isActive, isFalse);
            if (statusCode == null) {
              expect(replacement, isNotNull);
              expect(replacement, isNot(same(sessions.single)));
              sessions.add(replacement!);
              expect(relay.openedGateways, hasLength(2));
              expect(retirements, [contains('cause=lifecycle')]);
            } else {
              expect(replacement, isNull);
              expect(relay.openedGateways, hasLength(1));
              expect(retirements, [contains('cause=error')]);
            }
          } finally {
            AppLogger.instance.clearSessionSink();
            container.dispose();
            if (!gateways.isCompleted) gateways.complete({});
            for (final session in sessions) {
              await session.dispose(cause: HermesSocketRetireCause.lifecycle);
            }
            await db.close();
          }
        });
      }
    }
  });

  test(
    'completed same-account departure can restart the live session',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      );
      final relay = _StartupRelay(failFirstNetwork: false);
      var deviceIdReads = 0;
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWith((ref) async {
            deviceIdReads++;
            return '11111111-1111-4111-8111-111111111111';
          }),
          hermesMessengerRepositoryProvider.overrideWithValue(
            _EmptyRepository(),
          ),
          syncIdentityGuardProvider.overrideWithValue(guard),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      expect(
        await container.read(hermesRelaySessionProvider.future),
        isNotNull,
      );
      final departure = container.read(authDepartureCoordinatorProvider);
      final resumeHandle = await departure.prepareReversible();
      container.invalidate(hermesRelayLocalDeviceIdProvider);
      container.invalidate(hermesRelaySessionProvider);
      expect(await container.read(hermesRelaySessionProvider.future), isNull);
      await resumeHandle!.resume();

      expect(
        await container.read(hermesRelaySessionProvider.future),
        isNotNull,
      );
      expect(relay.listGatewayCalls, 2);
      expect(deviceIdReads, 2);
    },
  );

  test('stale offline flag does not prevent a working relay send', () async {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final db = createTestDatabase();
    final repository = DriftHermesMessengerRepository(db);
    final relay = _OwnershipRelay();
    final container = _ownershipContainer(
      userId: userId,
      identity: identity,
      guard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      ),
      repository: repository,
      relay: relay,
      networkStatus: () => NetworkStatus.offline,
    );
    container.read(hermesRelaySendRequestedProvider.notifier).state = true;
    final sub = container.listen(hermesRelaySessionProvider, (_, _) {});
    try {
      final session = await container.read(hermesRelaySessionProvider.future);
      expect(session, isNotNull);
      final conversationId =
          (await db.select(db.hermesChannelBindings).getSingle())
              .conversationId;
      await repository.queueText(
        conversationId: conversationId,
        text: 'working network',
      );
      await relay.firstSubmitEntered.future;
      relay.releaseFirstSubmit();
      await session!.waitForIdle();
      expect(relay.submitCalls, 1);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    } finally {
      relay.releaseFirstSubmit();
      sub.close();
      container.dispose();
      await db.close();
    }
  });

  test(
    'session rebuild waits for the held predecessor before recovery',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      );
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: guard,
        repository: repository,
        relay: relay,
        networkStatus: () => NetworkStatus.online,
      );
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        expect(
          await container.read(hermesRelaySessionProvider.future),
          isNotNull,
        );
        final conversationId =
            (await db.select(db.hermesChannelBindings).getSingle())
                .conversationId;
        await repository.queueText(
          conversationId: conversationId,
          text: 'one owner at a time',
        );
        await relay.firstSubmitEntered.future;

        container.invalidate(hermesRelaySessionProvider);
        final replacement = container.read(hermesRelaySessionProvider.future);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(relay.submitCalls, 1);
        expect(
          (await db.select(db.hermesOutboxItems).getSingle()).state,
          HermesOutboxState.attempting,
        );
        relay.releaseFirstSubmit();
        expect(await replacement, isNotNull);
        await _eventually(() => relay.submitCalls == 2);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      } finally {
        relay.releaseFirstSubmit();
        subscription.close();
        container.dispose();
        await db.close();
      }
    },
  );

  test('two rapid rebuilds let only the newest waiting owner start', () async {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final db = createTestDatabase();
    final repository = DriftHermesMessengerRepository(db);
    final relay = _OwnershipRelay();
    final container = _ownershipContainer(
      userId: userId,
      identity: identity,
      guard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      ),
      repository: repository,
      relay: relay,
      networkStatus: () => NetworkStatus.online,
    );
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    try {
      await container.read(hermesRelaySessionProvider.future);
      final conversationId =
          (await db.select(db.hermesChannelBindings).getSingle())
              .conversationId;
      await repository.queueText(
        conversationId: conversationId,
        text: 'rapid replacement',
      );
      await relay.firstSubmitEntered.future;

      container.invalidate(hermesRelaySessionProvider);
      final superseded = container.read(hermesRelaySessionProvider.future);
      await Future<void>.delayed(Duration.zero);
      container.invalidate(hermesRelaySessionProvider);
      final newest = container.read(hermesRelaySessionProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(relay.submitCalls, 1);
      relay.releaseFirstSubmit();
      expect(await newest, isNotNull);
      await superseded;
      await _eventually(() => relay.submitCalls == 2);
      expect(relay.listGatewayCalls, 2);
    } finally {
      relay.releaseFirstSubmit();
      subscription.close();
      container.dispose();
      await db.close();
    }
  });

  test(
    'offline then online replacement cannot overtake a held owner',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      var networkStatus = NetworkStatus.online;
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: repository,
        relay: relay,
        networkStatus: () => networkStatus,
      );
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        await container.read(hermesRelaySessionProvider.future);
        final conversationId =
            (await db.select(db.hermesChannelBindings).getSingle())
                .conversationId;
        await repository.queueText(
          conversationId: conversationId,
          text: 'connectivity replacement',
        );
        await relay.firstSubmitEntered.future;

        networkStatus = NetworkStatus.offline;
        container.invalidate(networkStatusProvider);
        final offlineOwner = container.read(hermesRelaySessionProvider.future);
        await Future<void>.delayed(Duration.zero);
        networkStatus = NetworkStatus.online;
        container.invalidate(networkStatusProvider);
        final onlineOwner = container.read(hermesRelaySessionProvider.future);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(relay.submitCalls, 1);
        expect(
          (await db.select(db.hermesOutboxItems).getSingle()).state,
          HermesOutboxState.attempting,
        );
        relay.releaseFirstSubmit();
        await offlineOwner;
        expect(await onlineOwner, isNotNull);
        await _eventually(() => relay.submitCalls == 2);
        expect(relay.listGatewayCalls, 2);
      } finally {
        relay.releaseFirstSubmit();
        subscription.close();
        container.dispose();
        await db.close();
      }
    },
  );

  test(
    'same-account binding recreation shares the predecessor drain',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: repository,
        relay: relay,
        networkStatus: () => NetworkStatus.online,
        localDeviceId: (_) async => '11111111-1111-4111-8111-111111111111',
      );
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        await container.read(hermesRelaySessionProvider.future);
        final conversationId =
            (await db.select(db.hermesChannelBindings).getSingle())
                .conversationId;
        await repository.queueText(
          conversationId: conversationId,
          text: 'binding replacement',
        );
        await relay.firstSubmitEntered.future;

        container.invalidate(hermesRelayLocalDeviceIdProvider);
        final replacement = container.read(hermesRelaySessionProvider.future);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(relay.submitCalls, 1);
        relay.releaseFirstSubmit();
        expect(await replacement, isNotNull);
        await _eventually(() => relay.submitCalls == 2);
      } finally {
        relay.releaseFirstSubmit();
        subscription.close();
        container.dispose();
        await db.close();
      }
    },
  );

  test(
    'auth departure cancels a waiting replacement before it starts',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      final relay = _OwnershipRelay();
      final container = _ownershipContainer(
        userId: userId,
        identity: identity,
        guard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
        repository: repository,
        relay: relay,
        networkStatus: () => NetworkStatus.online,
      );
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        await container.read(hermesRelaySessionProvider.future);
        final conversationId =
            (await db.select(db.hermesChannelBindings).getSingle())
                .conversationId;
        await repository.queueText(
          conversationId: conversationId,
          text: 'departure wins',
        );
        await relay.firstSubmitEntered.future;

        container.invalidate(hermesRelaySessionProvider);
        final waiting = container.read(hermesRelaySessionProvider.future);
        final departure = container
            .read(authDepartureCoordinatorProvider)
            .prepare();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(relay.submitCalls, 1);

        relay.releaseFirstSubmit();
        await departure;
        expect(await waiting, isNull);
        expect(relay.submitCalls, 1);
      } finally {
        relay.releaseFirstSubmit();
        subscription.close();
        container.dispose();
        await db.close();
      }
    },
  );

  test(
    'auth departure drains an already admitted management mutation',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      final db = createTestDatabase();
      final relay = _ManagementRelay(holdCreate: true);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData('11111111-1111-4111-8111-111111111111'),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      try {
        final repository = container.read(
          hermesManagementRemoteRepositoryProvider,
        )!;
        final operation = repository.beginOperation();
        final mutation = operation.createChannel(
          gatewayId: 'gateway-one',
          displayName: 'General',
        );
        await relay.createStarted.future;

        final departure = container
            .read(authDepartureCoordinatorProvider)
            .prepare();
        var departureFinished = false;
        unawaited(departure.then((_) => departureFinished = true));
        await Future<void>.delayed(Duration.zero);
        expect(departureFinished, isFalse);

        relay.releaseCreate();
        await mutation;
        expect(departureFinished, isFalse);
        operation.close();
        await departure;

        expect(relay.createCalls, 1);
        expect(
          () => repository.beginOperation(),
          throwsA(
            isA<HermesManagementRepositoryException>().having(
              (error) => error.failure,
              'failure',
              HermesManagementRepositoryFailure.departureFenced,
            ),
          ),
        );
      } finally {
        relay.releaseCreate();
        container.dispose();
        await db.close();
      }
    },
  );

  test(
    'successful create after partition loss is applied but needs refresh',
    () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      var partitionStatus = LocalDataPartitionStatus.ready;
      final database = createTestDatabase();
      final adapter = _TerminalRelayAdapter('account_deleting');
      final dio = Dio()..httpClientAdapter = adapter;
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
        partitionStatus: () => partitionStatus,
      );
      final relay = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _GuardBackedRelayAuth(guard),
        socketConnector: _TerminalSocketConnector(),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData('11111111-1111-4111-8111-111111111111'),
          ),
          syncIdentityGuardProvider.overrideWithValue(guard),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final subscription = container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        final mutation = container
            .read(hermesManagementControllerProvider.notifier)
            .createChannel('gateway-one', 'General');
        await adapter.createStarted.future;

        partitionStatus = LocalDataPartitionStatus.switching;
        adapter.releaseCreate();
        final result = await mutation;

        expect(result.outcome, HermesManagementOutcome.appliedRefreshPending);
        expect(result.problem, HermesManagementProblem.unauthenticated);
        expect(
          adapter.requests
              .where(
                (request) =>
                    request.method == 'POST' &&
                    request.uri.path.endsWith('/channels'),
              )
              .length,
          1,
        );
        expect(adapter.listGatewayCalls, 0);
        expect(
          await database.select(database.hermesChannelBindings).get(),
          isEmpty,
        );
        final state = container.read(hermesManagementControllerProvider);
        expect(state.gateways, isEmpty);
        expect(state.enrollment.status, HermesEnrollmentStatus.none);
        expect(state.enrollment.code, isNull);
      } finally {
        partitionStatus = LocalDataPartitionStatus.ready;
        adapter.releaseCreate();
        subscription.close();
        container.dispose();
        dio.close(force: true);
        await database.close();
      }
    },
  );

  for (final fault in [
    'local_pin',
    'http_409',
    'malformed_channels',
    'http_500',
    'malformed_gateway',
    'timeout',
  ]) {
    test('H2PAIR isolates $fault and keeps the other gateway fresh', () async {
      final fixture = _heldManagementFixture(
        secondGateway: 'gw-two',
        fault: fault,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final operation = fixture.container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      try {
        fixture.adapter.releaseResponse();
        final topology = await operation.refresh();
        expect(topology.gateways.map((g) => g.gatewayId), ['gw-two']);
        expect(topology.isComplete, isFalse);
        expect(topology.gatewayListIsComplete, fault != 'malformed_gateway');
        expect(topology.unreadableGatewayIds, {
          if (fault != 'malformed_gateway') 'gw-one',
        });
        expect(topology.gateways.single.connected, isTrue);
        expect(topology.gateways.single.channels.single.displayName, 'General');
        expect(
          fixture.container
              .read(hermesDiscoveredGatewaysProvider)
              .single
              .gatewayId,
          'gw-two',
        );
        final diagnostics = logs.where(
          (line) =>
              line.contains('event=api.hermes_management.') &&
              line.contains('operation=refresh') &&
              line.contains(
                fault == 'timeout'
                    ? 'reason=gateway_read_unknown'
                    : 'reason=gateway_unreadable',
              ),
        );
        expect(diagnostics, isNotEmpty);
        for (final diagnostic in diagnostics) {
          expect(
            diagnostic,
            contains(fault == 'timeout' ? '.timed_out' : '.degraded'),
          );
          expect(
            diagnostic,
            contains(
              'errorCode=${switch (fault) {
                'local_pin' => 'hermes_legacy_route_blocked',
                'timeout' => 'provider_timeout',
                _ => 'hermes_management_gateway_unreadable',
              }}',
            ),
          );
          expect(diagnostic, contains('errorRuntimeType='));
          expect(diagnostic, contains('gatewayRef='));
        }
        if (fault == 'local_pin') {
          expect(
            fixture.adapter.requests.where(
              (r) => r.uri.path.contains('gw-one/channels'),
            ),
            isEmpty,
          );
          expect(
            logs.join(),
            contains('errorCode=hermes_legacy_route_blocked'),
          );
        }
      } finally {
        operation.close();
        fixture.container.dispose();
        fixture.dio.close(force: true);
        await fixture.database.close();
      }
    });
  }

  for (final fault in [
    'local_pin',
    'http_500',
    'malformed_channels',
    'timeout',
  ]) {
    test(
      'H2PAIR pairing commit reattaches the first Simple socket despite second route $fault',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final identity = LocalDataIdentity.authenticated('account-one');
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        final pins = HermesE2eGatewayStore(
          identity: identity,
          requireCurrent: () {},
        );
        final adapter = _HeldManagementSuccessAdapter(
          channelGatewayId: 'gw-one',
          firstGateway: 'gw-one',
          secondGateway: 'gw-two',
        )..releaseResponse();
        final dio = Dio()..httpClientAdapter = adapter;
        final guard = SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => 'account-one',
        );
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _GuardBackedRelayAuth(guard),
          requireLegacy: pins.requireLegacy,
        );
        final relay = _PairingTopologyRelay(client);
        final container = _ownershipContainer(
          userId: 'account-one',
          identity: identity,
          guard: guard,
          repository: repository,
          relay: relay,
          networkStatus: () => NetworkStatus.online,
        );
        final subscription = container.listen(
          hermesRelaySessionProvider,
          (_, _) {},
        );
        try {
          final first = await container.read(hermesRelaySessionProvider.future);
          expect(relay.openedGateways, contains('gw-one'));
          final openedBefore = relay.openedGateways
              .where((g) => g == 'gw-one')
              .length;
          // Recreate the persisted pin produced by the shipped migration flow. New
          // pairing must not erase this historical no-downgrade authority.
          if (fault == 'local_pin') {
            await const FlutterSecureStorage().write(
              key: 'unboundchat.${identity.namespace}.e2e_gateways_v1',
              value: jsonEncode({
                'gw-encrypted': {
                  'mode': 'e2e_v1',
                  'url': 'wss://mailbox.example/e2e/v1',
                  'routing': 'hosted',
                  'legacySource': 'gw-two',
                },
              }),
            );
          }
          if (fault != 'local_pin') {
            adapter.fault = fault;
            adapter.faultGateway = 'gw-two';
          }
          final paired = await _pairedProtocol(identity, 'gw-encrypted');
          await pins.paired(
            paired,
            url: 'wss://mailbox.example/e2e/v1',
            routing: 'hosted',
          );
          container.invalidate(hermesE2eGatewaysProvider);
          final next = await container.read(hermesRelaySessionProvider.future);
          expect(next, isNotNull);
          if (fault != 'local_pin') {
            expect(logs.join(), contains('operation=gateway_channels'));
            expect(
              logs.join(),
              contains(
                fault == 'timeout'
                    ? 'reason=gateway_read_unknown'
                    : 'reason=gateway_unreadable',
              ),
            );
            expect(logs.join(), contains('errorRuntimeType='));
            expect(logs.join(), contains('errorCode='));
          }

          expect(identical(first, next), isFalse);
          expect(
            relay.openedGateways.where((g) => g == 'gw-one').length,
            greaterThan(openedBefore),
          );
          expect(
            (await db.select(db.hermesGatewayAccounts).get())
                .where((g) => g.gatewayId == 'gw-one')
                .single
                .availability,
            HermesGatewayAvailability.available,
          );
          if (fault == 'local_pin') {
            await expectLater(
              pins.requireLegacy('gw-two'),
              throwsFormatException,
            );
          }
        } finally {
          relay.releaseFirstSubmit();
          subscription.close();
          container.dispose();
          dio.close(force: true);
          await db.close();
        }
      },
    );
  }

  test(
    'real ownership loss keeps certainty for every management mutation',
    () async {
      final cases =
          <
            ({
              String name,
              Future<HermesManagementResult> Function(
                HermesManagementController controller,
              )
              invoke,
            })
          >[
            (
              name: 'enrollment',
              invoke: (controller) => controller.issueEnrollmentCode(),
            ),
            (
              name: 'create',
              invoke: (controller) =>
                  controller.createChannel('gateway-one', 'General'),
            ),
            (
              name: 'rename',
              invoke: (controller) => controller.renameChannel(
                'gateway-one',
                '30000000-0000-4000-8000-000000000001',
                'News',
              ),
            ),
            (
              name: 'archive',
              invoke: (controller) => controller.setArchived(
                'gateway-one',
                '30000000-0000-4000-8000-000000000001',
                true,
              ),
            ),
            (
              name: 'delete channel',
              invoke: (controller) => controller.deleteChannel(
                'gateway-one',
                '30000000-0000-4000-8000-000000000001',
              ),
            ),
            (
              name: 'revoke gateway',
              invoke: (controller) => controller.revokeGateway('gateway-one'),
            ),
          ];

      for (final testCase in cases) {
        final fixture = _heldManagementFixture();
        final subscription = fixture.container.listen(
          hermesManagementControllerProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        try {
          final mutation = testCase.invoke(
            fixture.container.read(hermesManagementControllerProvider.notifier),
          );
          await fixture.adapter.responseStarted.future;
          fixture.loseOwnership();
          fixture.adapter.releaseResponse();

          final result = await mutation;
          final state = fixture.container.read(
            hermesManagementControllerProvider,
          );
          expect(
            result.outcome,
            HermesManagementOutcome.appliedRefreshPending,
            reason: testCase.name,
          );
          expect(
            result.problem,
            HermesManagementProblem.unauthenticated,
            reason: testCase.name,
          );
          expect(fixture.adapter.requests, hasLength(1));
          expect(state.gateways, isEmpty);
          expect(state.enrollment.status, HermesEnrollmentStatus.none);
          expect(state.enrollment.code, isNull);
          expect(
            await fixture.database
                .select(fixture.database.hermesGatewayAccounts)
                .get(),
            isEmpty,
          );
          expect(
            await fixture.database
                .select(fixture.database.hermesChannelBindings)
                .get(),
            isEmpty,
          );
        } finally {
          fixture.adapter.releaseResponse();
          subscription.close();
          fixture.container.dispose();
          fixture.dio.close(force: true);
          await fixture.database.close();
        }
      }
    },
  );

  test(
    // A Simple-mode (legacy) gateway has no E2E binding. 1.5.184 hid it here
    // and the picker lost every Simple agent; 1.5.193 restores this contract.
    'management discovery reaches picker before chat session sync',
    () async {
      final fixture = _heldManagementFixture(sessionPending: true);
      final subscription = fixture.container.listen(
        availableConversationEnginesProvider,
        (_, _) {},
      );
      final operation = fixture.container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      try {
        expect(
          await fixture.database
              .select(fixture.database.hermesGatewayAccounts)
              .get(),
          isEmpty,
        );
        final refresh = operation.refresh();
        await fixture.adapter.responseStarted.future;
        fixture.adapter.releaseResponse();
        final topology = await refresh;
        expect(topology.gateways.single.connected, isTrue);
        final engines = await fixture.container.read(
          availableConversationEnginesProvider.future,
        );
        expect(engines, hasLength(1));
        expect(engines.single.available, isTrue);
        expect(engines.single.usesE2e, isFalse);
        expect(fixture.container.exists(hermesRelaySessionProvider), isFalse);
        final catalog = fixture.container
            .read(boundChatEngineCatalogProvider)
            .requireValue;
        expect(catalog.state, ChatEngineCatalogState.ready);
        expect(catalog.agents.single.canCreateDraft, isTrue);
        expect(
          fixture.container.read(hermesRelaySessionProvider).isLoading,
          isTrue,
        );
        fixture.container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated('other-account'));
        await fixture.container.pump();
        expect(
          await fixture.container.read(
            availableConversationEnginesProvider.future,
          ),
          isEmpty,
        );
        fixture.loseOwnership();
      } finally {
        operation.close();
        subscription.close();
        fixture.container.dispose();
        fixture.dio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'closed management operation rejects a held enrollment success',
    () async {
      final fixture = _heldManagementFixture();
      final operation = fixture.container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      try {
        final response = operation.issueEnrollmentCode();
        await fixture.adapter.responseStarted.future;
        operation.close();
        final rejected = expectLater(
          response,
          throwsA(isA<HermesManagementResponseWithoutAuthority>()),
        );
        fixture.adapter.releaseResponse();
        await rejected;
      } finally {
        fixture.adapter.releaseResponse();
        operation.close();
        fixture.container.dispose();
        fixture.dio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  for (final answer in ['401', '403', 'account_deleting', 'account_deleted']) {
    for (final state in [
      'switching',
      'error',
      'provider rebuilt',
      'database replaced',
      'operation closed',
      'account changed',
      'identity changed',
      'client replaced',
    ]) {
      test('management authority matrix $answer / $state', () async {
        final fixture = _heldManagementFixture();
        final successorDatabase = createTestDatabase();
        final successorDio = Dio();
        final successorClient = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: successorDio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = fixture.container;
        final repository = container.read(
          hermesManagementRemoteRepositoryProvider,
        )!;
        final authority = container.read(hermesAccountAuthorityProvider);
        final operation = repository.beginOperation();
        final record = ![
          'account changed',
          'identity changed',
          'client replaced',
        ].contains(state);
        final terminal = answer.startsWith('account_');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          final response = operation.issueEnrollmentCode();
          await fixture.adapter.responseStarted.future;
          switch (state) {
            case 'switching':
              fixture.setPartitionStatus(LocalDataPartitionStatus.switching);
              container
                  .read(localDataPartitionAccessProvider.notifier)
                  .setAccess(LocalDataPartitionAccess.switching);
            case 'error':
              fixture.setPartitionStatus(LocalDataPartitionStatus.error);
              container
                  .read(localDataPartitionAccessProvider.notifier)
                  .setAccess(LocalDataPartitionAccess.error);
            case 'provider rebuilt':
              container.invalidate(hermesManagementRemoteRepositoryProvider);
              operation.close();
            case 'database replaced':
              container.read(fixture.selectedDatabase.notifier).state =
                  successorDatabase;
            case 'operation closed':
              operation.close();
            case 'account changed':
              container.read(fixture.selectedUser.notifier).state = _user(
                'account-two',
              );
            case 'identity changed':
              container
                  .read(localDataIdentityProvider.notifier)
                  .setForTesting(
                    LocalDataIdentity.authenticated('account-two'),
                  );
            case 'client replaced':
              container.read(fixture.selectedClient.notifier).state =
                  successorClient;
          }
          await container.pump();
          final successor = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          expect(identical(successor, repository), state == 'operation closed');
          fixture.adapter.enrollmentStatus = terminal ? 409 : int.parse(answer);
          fixture.adapter.enrollmentError = terminal ? answer : 'unauthorized';
          final rejected = expectLater(
            response,
            throwsA(isA<HermesRelayTransportException>()),
          );
          fixture.adapter.releaseResponse();
          await rejected;
          expect(authority.terminal, record && terminal);
          expect(authority.authorizationRejected, record && !terminal);
          final currentAuthority = container.read(
            hermesAccountAuthorityProvider,
          );
          if (state == 'identity changed') {
            expect(currentAuthority, isNot(same(authority)));
            expect(currentAuthority.terminal, isFalse);
            expect(currentAuthority.authorizationRejected, isFalse);
          } else {
            expect(currentAuthority, same(authority));
          }
          fixture.setPartitionStatus(LocalDataPartitionStatus.ready);
          container
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          await container.pump();
          final currentRepository = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          if (record) {
            expect(
              currentRepository.beginOperation,
              throwsA(isA<HermesManagementRepositoryException>()),
            );
          } else {
            // Identity/account switches have their own admission guard.
            if (state == 'client replaced') {
              currentRepository.beginOperation().close();
            }
          }
          expect(
            logs.join('\n'),
            record
                ? contains('reason=account_authority_recorded')
                : isNot(contains('reason=account_authority_recorded')),
          );
          expect(
            await fixture.database
                .select(fixture.database.hermesGatewayAccounts)
                .get(),
            isEmpty,
          );
          expect(
            await successorDatabase
                .select(successorDatabase.hermesGatewayAccounts)
                .get(),
            isEmpty,
          );
        } finally {
          AppLogger.instance.clearSessionSink();
          fixture.adapter.releaseResponse();
          operation.close();
          container.dispose();
          fixture.dio.close(force: true);
          successorDio.close(force: true);
          await fixture.database.close();
          await successorDatabase.close();
        }
      });
    }
  }

  for (final answer in ['401', '403', 'account_deleting', 'account_deleted']) {
    test(
      'management authority re-read: a same-account $answer dropped by a replaced client is recorded by one current-client read',
      () async {
        final fixture = _heldManagementFixture();
        final container = fixture.container;
        final successorAdapter = _HeldManagementSuccessAdapter(
          channelGatewayId: 'gateway-one',
        );
        final successorDio = Dio()..httpClientAdapter = successorAdapter;
        final authority = container.read(hermesAccountAuthorityProvider);
        final operation = container
            .read(hermesManagementRemoteRepositoryProvider)!
            .beginOperation();
        final terminal = answer.startsWith('account_');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          final response = operation.issueEnrollmentCode();
          await fixture.adapter.responseStarted.future;
          await _replaceRelayClient(
            fixture.container,
            fixture.selectedClient,
            successorDio,
          );
          final discovered = container.read(hermesDiscoveredGatewaysProvider);
          _answerAuthority(fixture.adapter, answer);
          _answerAuthority(successorAdapter, answer, gatewayList: true);
          await _rejectHeld(fixture.adapter, [response]);
          expect(authority.terminal, isFalse);
          expect(authority.authorizationRejected, isFalse);
          expect(
            _linesWith(logs, ['reason=authority_answer_dropped']).single,
            contains('httpStatus=${terminal ? 409 : answer}'),
          );
          expect(
            _linesWith(logs, ['reason=account_authority_recorded']),
            isEmpty,
          );

          operation.close();
          await _eventually(() => successorAdapter.requests.isNotEmpty);
          expect(successorAdapter.requests.single.method, 'GET');
          expect(
            successorAdapter.requests.single.uri.path,
            endsWith('/v1/relay/gateways'),
          );
          successorAdapter.releaseResponse();
          await _eventually(
            () =>
                terminal ? authority.terminal : authority.authorizationRejected,
          );
          expect(authority.terminal, terminal);
          expect(authority.authorizationRejected, !terminal);
          expect(
            _linesWith(logs, ['reason=account_authority_recorded']),
            hasLength(1),
          );
          expect(
            _linesWith(logs, [
              'event=api.hermes_management.ok',
              'operation=authority_reobserve',
              'reason=recorded',
            ]),
            hasLength(1),
          );
          expect(
            container
                .read(hermesManagementRemoteRepositoryProvider)!
                .beginOperation,
            throwsA(isA<HermesManagementRepositoryException>()),
          );
          expect(
            await fixture.database
                .select(fixture.database.hermesGatewayAccounts)
                .get(),
            isEmpty,
          );
          expect(container.read(hermesDiscoveredGatewaysProvider), discovered);
        } finally {
          AppLogger.instance.clearSessionSink();
          fixture.adapter.releaseResponse();
          successorAdapter.releaseResponse();
          operation.close();
          container.dispose();
          fixture.dio.close(force: true);
          successorDio.close(force: true);
          await fixture.database.close();
        }
      },
    );
  }

  test(
    'management authority re-read: concurrent dropped answers share one current-client read',
    () async {
      final fixture = _heldManagementFixture();
      final container = fixture.container;
      final successorAdapter = _HeldManagementSuccessAdapter(
        channelGatewayId: 'gateway-one',
      )..releaseResponse();
      final successorDio = Dio()..httpClientAdapter = successorAdapter;
      final authority = container.read(hermesAccountAuthorityProvider);
      final repository = container.read(
        hermesManagementRemoteRepositoryProvider,
      )!;
      final first = repository.beginOperation();
      final second = repository.beginOperation();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        final responses = [
          first.issueEnrollmentCode(),
          second.issueEnrollmentCode(),
        ];
        await _eventually(() => fixture.adapter.requests.length == 2);
        await _replaceRelayClient(
          container,
          fixture.selectedClient,
          successorDio,
        );
        _answerAuthority(fixture.adapter, '401');
        _answerAuthority(successorAdapter, '401', gatewayList: true);
        await _rejectHeld(fixture.adapter, responses);
        expect(
          _linesWith(logs, ['reason=authority_answer_dropped']),
          hasLength(2),
        );

        first.close();
        second.close();
        await _eventually(() => successorAdapter.requests.isNotEmpty);
        await _eventually(() => authority.authorizationRejected);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          successorAdapter.requests.single.uri.path,
          endsWith('/v1/relay/gateways'),
        );
        expect(
          _linesWith(logs, ['reason=account_authority_recorded']),
          hasLength(1),
        );
        expect(
          _linesWith(logs, [
            'event=api.hermes_management.started',
            'operation=authority_reobserve',
          ]),
          hasLength(1),
        );
        expect(_linesWith(logs, ['reason=refused']), isEmpty);
        expect(
          _linesWith(logs, ['operation=authority_reobserve']),
          hasLength(2),
        );
      } finally {
        AppLogger.instance.clearSessionSink();
        fixture.adapter.releaseResponse();
        first.close();
        second.close();
        container.dispose();
        fixture.dio.close(force: true);
        successorDio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'management authority re-read: an answer reaching a lease closed before it arrived asks for one current-client read',
    () async {
      final fixture = _heldManagementFixture();
      final container = fixture.container;
      final successorAdapter = _HeldManagementSuccessAdapter(
        channelGatewayId: 'gateway-one',
      )..releaseResponse();
      final successorDio = Dio()..httpClientAdapter = successorAdapter;
      final authority = container.read(hermesAccountAuthorityProvider);
      final operation = container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        final response = operation.issueEnrollmentCode();
        await fixture.adapter.responseStarted.future;
        await _replaceRelayClient(
          container,
          fixture.selectedClient,
          successorDio,
        );
        _answerAuthority(fixture.adapter, '401');
        _answerAuthority(successorAdapter, '401', gatewayList: true);
        operation.close();
        await _rejectHeld(fixture.adapter, [response]);
        expect(
          _linesWith(logs, ['reason=authority_answer_dropped']),
          hasLength(1),
        );

        await _eventually(() => authority.authorizationRejected);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          successorAdapter.requests.single.uri.path,
          endsWith('/v1/relay/gateways'),
        );
        expect(
          _linesWith(logs, ['reason=account_authority_recorded']),
          hasLength(1),
        );
        expect(
          _linesWith(logs, ['operation=authority_reobserve']),
          hasLength(2),
        );
      } finally {
        AppLogger.instance.clearSessionSink();
        fixture.adapter.releaseResponse();
        operation.close();
        container.dispose();
        fixture.dio.close(force: true);
        successorDio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'management authority re-read: a dropped answer the current client does not reproduce records and publishes nothing',
    () async {
      final fixture = _heldManagementFixture();
      final container = fixture.container;
      final successorAdapter = _HeldManagementSuccessAdapter(
        channelGatewayId: 'gateway-one',
      )..releaseResponse();
      final successorDio = Dio()..httpClientAdapter = successorAdapter;
      final authority = container.read(hermesAccountAuthorityProvider);
      final operation = container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final notReproduced = [
        'event=api.hermes_management.ok',
        'operation=authority_reobserve',
        'reason=not_reproduced',
      ];
      try {
        final response = operation.issueEnrollmentCode();
        await fixture.adapter.responseStarted.future;
        await _replaceRelayClient(
          container,
          fixture.selectedClient,
          successorDio,
        );
        final discovered = container.read(hermesDiscoveredGatewaysProvider);
        final observation = container.read(hermesRelayObservationProvider);
        final absent = container.read(hermesManagementAbsentGatewayIdsProvider);
        _answerAuthority(fixture.adapter, '401');
        await _rejectHeld(fixture.adapter, [response]);
        expect(
          _linesWith(logs, ['reason=authority_answer_dropped']),
          hasLength(1),
        );

        operation.close();
        await _eventually(() => _linesWith(logs, notReproduced).isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          container.read(hermesDiscoveredGatewaysProvider),
          same(discovered),
        );
        expect(container.read(hermesRelayObservationProvider), observation);
        expect(
          container.read(hermesManagementAbsentGatewayIdsProvider),
          absent,
        );
        expect(
          successorAdapter.requests.single.uri.path,
          endsWith('/v1/relay/gateways'),
        );
        expect(_linesWith(logs, notReproduced), hasLength(1));
        expect(
          _linesWith(logs, ['reason=account_authority_recorded']),
          isEmpty,
        );
        expect(authority.terminal, isFalse);
        expect(authority.authorizationRejected, isFalse);
        expect(
          await fixture.database
              .select(fixture.database.hermesGatewayAccounts)
              .get(),
          isEmpty,
        );
      } finally {
        AppLogger.instance.clearSessionSink();
        fixture.adapter.releaseResponse();
        operation.close();
        container.dispose();
        fixture.dio.close(force: true);
        successorDio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'management authority re-read: a re-read dropped by a second replacement reads once more on the newest client and stops',
    () async {
      final fixture = _heldManagementFixture();
      final container = fixture.container;
      final firstAdapter = _HeldManagementSuccessAdapter(
        channelGatewayId: 'gateway-one',
      );
      final firstDio = Dio()..httpClientAdapter = firstAdapter;
      final secondAdapter = _HeldManagementSuccessAdapter(
        channelGatewayId: 'gateway-one',
      )..releaseResponse();
      final secondDio = Dio()..httpClientAdapter = secondAdapter;
      final authority = container.read(hermesAccountAuthorityProvider);
      final operation = container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        final response = operation.issueEnrollmentCode();
        await fixture.adapter.responseStarted.future;
        await _replaceRelayClient(container, fixture.selectedClient, firstDio);
        _answerAuthority(fixture.adapter, '401');
        _answerAuthority(firstAdapter, '401', gatewayList: true);
        _answerAuthority(secondAdapter, '401', gatewayList: true);
        await _rejectHeld(fixture.adapter, [response]);

        operation.close();
        await _eventually(() => firstAdapter.requests.length == 1);
        await _replaceRelayClient(container, fixture.selectedClient, secondDio);
        firstAdapter.releaseResponse();
        await _eventually(() => authority.authorizationRejected);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        for (final adapter in [firstAdapter, secondAdapter]) {
          expect(adapter.requests.single.method, 'GET');
          expect(
            adapter.requests.single.uri.path,
            endsWith('/v1/relay/gateways'),
          );
        }
        expect(
          _linesWith(logs, [
            'operation=authority_reobserve',
            'reason=authority_not_current',
          ]),
          hasLength(1),
        );
        expect(
          _linesWith(logs, ['reason=account_authority_recorded']),
          hasLength(1),
        );
      } finally {
        AppLogger.instance.clearSessionSink();
        fixture.adapter.releaseResponse();
        firstAdapter.releaseResponse();
        operation.close();
        container.dispose();
        fixture.dio.close(force: true);
        firstDio.close(force: true);
        secondDio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'management authority re-read: re-reads dropped by two more replacements stop after the second round',
    () async {
      final fixture = _heldManagementFixture();
      final container = fixture.container;
      final adapters = [
        for (var index = 0; index < 3; index++)
          _HeldManagementSuccessAdapter(channelGatewayId: 'gateway-one'),
      ];
      final dios = [
        for (final adapter in adapters) Dio()..httpClientAdapter = adapter,
      ];
      adapters.last.releaseResponse();
      final authority = container.read(hermesAccountAuthorityProvider);
      final operation = container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final notCurrent = [
        'operation=authority_reobserve',
        'reason=authority_not_current',
      ];
      try {
        final response = operation.issueEnrollmentCode();
        await fixture.adapter.responseStarted.future;
        await _replaceRelayClient(container, fixture.selectedClient, dios[0]);
        _answerAuthority(fixture.adapter, '401');
        for (final adapter in adapters) {
          _answerAuthority(adapter, '401', gatewayList: true);
        }
        await _rejectHeld(fixture.adapter, [response]);
        expect(
          _linesWith(logs, ['reason=authority_answer_dropped']),
          hasLength(1),
        );

        operation.close();
        for (final round in [0, 1]) {
          await _eventually(() => adapters[round].requests.length == 1);
          await _replaceRelayClient(
            container,
            fixture.selectedClient,
            dios[round + 1],
          );
          adapters[round].releaseResponse();
        }
        await _eventually(() => _linesWith(logs, notCurrent).length == 2);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(adapters[2].requests, isEmpty);
        for (final adapter in adapters.take(2)) {
          expect(
            adapter.requests.single.uri.path,
            endsWith('/v1/relay/gateways'),
          );
        }
        expect(
          _linesWith(logs, [
            'event=api.hermes_management.started',
            'operation=authority_reobserve',
          ]),
          hasLength(2),
        );
        expect(_linesWith(logs, notCurrent), hasLength(2));
        expect(
          _linesWith(logs, ['reason=account_authority_recorded']),
          isEmpty,
        );
        expect(authority.authorizationRejected, isFalse);
      } finally {
        AppLogger.instance.clearSessionSink();
        fixture.adapter.releaseResponse();
        for (final adapter in adapters) {
          adapter.releaseResponse();
        }
        operation.close();
        container.dispose();
        fixture.dio.close(force: true);
        for (final dio in dios) {
          dio.close(force: true);
        }
        await fixture.database.close();
      }
    },
  );

  for (final (article, failure, event) in [
    ('a', '500', 'degraded'),
    ('a', 'timed out', 'timed_out'),
    ('an', 'owner-lost', 'observed'),
  ]) {
    test(
      'management authority re-read: $article $failure re-read records nothing and logs $event',
      () async {
        final fixture = _heldManagementFixture();
        final container = fixture.container;
        final successorAdapter =
            _HeldManagementSuccessAdapter(channelGatewayId: 'gateway-one')
              ..gatewayListStatus = failure == '500' ? 500 : 200
              ..gatewayListTimesOut = failure == 'timed out';
        if (failure != 'owner-lost') successorAdapter.releaseResponse();
        final successorDio = Dio()..httpClientAdapter = successorAdapter;
        final authority = container.read(hermesAccountAuthorityProvider);
        final operation = container
            .read(hermesManagementRemoteRepositoryProvider)!
            .beginOperation();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        final reread = [
          'event=api.hermes_management.$event',
          'operation=authority_reobserve',
        ];
        try {
          final response = operation.issueEnrollmentCode();
          await fixture.adapter.responseStarted.future;
          await _replaceRelayClient(
            container,
            fixture.selectedClient,
            successorDio,
          );
          _answerAuthority(fixture.adapter, '401');
          await _rejectHeld(fixture.adapter, [response]);

          operation.close();
          if (failure == 'owner-lost') {
            await _eventually(() => successorAdapter.requests.isNotEmpty);
            fixture.loseOwnership();
            successorAdapter.releaseResponse();
          }
          await _eventually(() => _linesWith(logs, reread).isNotEmpty);
          expect(_linesWith(logs, reread).single, switch (failure) {
            '500' => contains('errorCode='),
            'owner-lost' => contains('reason=owner_changed'),
            _ => contains('failureClass=deadline'),
          });
          expect(successorAdapter.requests, hasLength(1));
          expect(authority.terminal, isFalse);
          expect(authority.authorizationRejected, isFalse);
          expect(
            _linesWith(logs, ['reason=account_authority_recorded']),
            isEmpty,
          );
        } finally {
          AppLogger.instance.clearSessionSink();
          fixture.adapter.releaseResponse();
          successorAdapter.releaseResponse();
          operation.close();
          container.dispose();
          fixture.dio.close(force: true);
          successorDio.close(force: true);
          await fixture.database.close();
        }
      },
    );
  }

  for (final state in ['account', 'identity']) {
    for (final answer in ['401', 'account_deleting']) {
      test(
        'management authority re-read: an answer dropped after an $state change reads nothing ($answer)',
        () async {
          final fixture = _heldManagementFixture();
          final container = fixture.container;
          final authority = container.read(hermesAccountAuthorityProvider);
          final operation = container
              .read(hermesManagementRemoteRepositoryProvider)!
              .beginOperation();
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          try {
            final response = operation.issueEnrollmentCode();
            await fixture.adapter.responseStarted.future;
            if (state == 'account') {
              container.read(fixture.selectedUser.notifier).state = _user(
                'account-two',
              );
            } else {
              container
                  .read(localDataIdentityProvider.notifier)
                  .setForTesting(
                    LocalDataIdentity.authenticated('account-two'),
                  );
            }
            await container.pump();
            container.read(hermesManagementRemoteRepositoryProvider);
            _answerAuthority(fixture.adapter, answer);
            await _rejectHeld(fixture.adapter, [response]);
            expect(
              _linesWith(logs, ['reason=authority_answer_dropped']),
              hasLength(1),
            );

            operation.close();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            expect(
              _linesWith(logs, ['operation=authority_reobserve']),
              isEmpty,
            );
            expect(
              fixture.adapter.requests.where(
                (request) => request.uri.path.endsWith('/gateways'),
              ),
              isEmpty,
            );
            final current = container.read(hermesAccountAuthorityProvider);
            for (final facts in {authority, current}) {
              expect(facts.terminal, isFalse);
              expect(facts.authorizationRejected, isFalse);
            }
          } finally {
            AppLogger.instance.clearSessionSink();
            fixture.adapter.releaseResponse();
            operation.close();
            container.dispose();
            fixture.dio.close(force: true);
            await fixture.database.close();
          }
        },
      );
    }
  }

  test(
    'management authority re-read: a successor that is not admissible is not read',
    () async {
      final fixture = _heldManagementFixture();
      final container = fixture.container;
      final successorAdapter = _HeldManagementSuccessAdapter(
        channelGatewayId: 'gateway-one',
      )..releaseResponse();
      final successorDio = Dio()..httpClientAdapter = successorAdapter;
      final authority = container.read(hermesAccountAuthorityProvider);
      final operation = container
          .read(hermesManagementRemoteRepositoryProvider)!
          .beginOperation();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final refused = ['operation=authority_reobserve', 'reason=refused'];
      try {
        final response = operation.issueEnrollmentCode();
        await fixture.adapter.responseStarted.future;
        await _replaceRelayClient(
          container,
          fixture.selectedClient,
          successorDio,
        );
        _answerAuthority(fixture.adapter, '401');
        _answerAuthority(successorAdapter, '401', gatewayList: true);
        await _rejectHeld(fixture.adapter, [response]);

        fixture.setPartitionStatus(LocalDataPartitionStatus.switching);
        operation.close();
        await _eventually(() => _linesWith(logs, refused).isNotEmpty);
        expect(
          _linesWith(logs, refused).single,
          contains('event=api.hermes_management.observed'),
        );
        expect(successorAdapter.requests, isEmpty);
        expect(authority.terminal, isFalse);
        expect(authority.authorizationRejected, isFalse);
      } finally {
        AppLogger.instance.clearSessionSink();
        fixture.adapter.releaseResponse();
        operation.close();
        container.dispose();
        fixture.dio.close(force: true);
        successorDio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  for (final replacement in ['database', 'client']) {
    for (final status in [200, 404]) {
      test(
        'retired management scope rejects held channels $status after $replacement replacement',
        () async {
          final fixture = _heldManagementFixture(holdChannels: true);
          final successorDatabase = createTestDatabase();
          final successorAdapter = _HeldManagementSuccessAdapter(
            channelGatewayId: 'gateway-one',
          )..releaseResponse();
          final successorDio = Dio()..httpClientAdapter = successorAdapter;
          final successorClient = HermesRelayClient(
            baseUri: Uri.parse('https://relay.example.test'),
            dio: successorDio,
            auth: _AlwaysFreshRelayAuth(),
            socketConnector: _TerminalSocketConnector(),
          );
          final container = fixture.container;
          final repository = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          final operation = repository.beginOperation();
          try {
            fixture.adapter.releaseResponse();
            final refresh = operation.refresh();
            await fixture.adapter.channelsStarted.future;
            if (replacement == 'database') {
              container.read(fixture.selectedDatabase.notifier).state =
                  successorDatabase;
            } else {
              container.read(fixture.selectedClient.notifier).state =
                  successorClient;
            }
            await container.pump();
            final successor = container.read(
              hermesManagementRemoteRepositoryProvider,
            )!;
            expect(identical(successor, repository), isFalse);
            final discovery = [
              HermesRelayManagementGateway(
                gatewayId: 'gateway-one',
                connected: false,
                createdAt: DateTime.utc(2026),
              ),
              HermesRelayManagementGateway(
                gatewayId: 'successor-only',
                connected: true,
                createdAt: DateTime.utc(2026),
              ),
            ];
            container.read(hermesDiscoveredGatewaysProvider.notifier).state =
                discovery;
            expect(
              container.read(hermesManagementAbsentGatewayIdsProvider),
              isEmpty,
            );
            final rejected = expectLater(
              refresh,
              throwsA(
                status == 200
                    ? isA<HermesManagementResponseWithoutAuthority>()
                    : isA<HermesManagementRepositoryException>().having(
                        (error) => error.failure,
                        'failure',
                        HermesManagementRepositoryFailure.ownershipBlocked,
                      ),
              ),
            );
            fixture.adapter.channelStatus = status;
            fixture.adapter.releaseChannels();
            await rejected;
            expect(
              container.read(hermesManagementAbsentGatewayIdsProvider),
              isEmpty,
            );
            expect(container.read(hermesDiscoveredGatewaysProvider), discovery);
          } finally {
            fixture.adapter.releaseChannels();
            operation.close();
            container.dispose();
            fixture.dio.close(force: true);
            successorDio.close(force: true);
            await fixture.database.close();
            await successorDatabase.close();
          }
        },
      );
    }
  }

  test(
    'real ownership loss does not publish a stale management read',
    () async {
      final fixture = _heldManagementFixture();
      final subscription = fixture.container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        final refresh = fixture.container
            .read(hermesManagementControllerProvider.notifier)
            .refresh();
        await fixture.adapter.responseStarted.future;
        fixture.loseOwnership();
        fixture.adapter.releaseResponse();

        final result = await refresh;
        final state = fixture.container.read(
          hermesManagementControllerProvider,
        );
        expect(result.outcome, HermesManagementOutcome.rejected);
        expect(result.problem, HermesManagementProblem.unauthenticated);
        expect(fixture.adapter.requests, hasLength(1));
        expect(state.gateways, isEmpty);
        expect(state.freshness, HermesTopologyFreshness.none);
        expect(state.lastSuccessfulRemoteObservationTime, isNull);
      } finally {
        fixture.adapter.releaseResponse();
        subscription.close();
        fixture.container.dispose();
        fixture.dio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'owner-mismatched create after ownership loss remains unknown',
    () async {
      final fixture = _heldManagementFixture(channelGatewayId: 'wrong-gateway');
      final subscription = fixture.container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        final mutation = fixture.container
            .read(hermesManagementControllerProvider.notifier)
            .createChannel('gateway-one', 'General');
        await fixture.adapter.responseStarted.future;
        fixture.loseOwnership();
        fixture.adapter.releaseResponse();

        final result = await mutation;
        final state = fixture.container.read(
          hermesManagementControllerProvider,
        );
        expect(result.outcome, HermesManagementOutcome.unknown);
        expect(result.problem, HermesManagementProblem.invalidResponse);
        expect(fixture.adapter.requests, hasLength(1));
        expect(state.gateways, isEmpty);
        expect(state.enrollment.code, isNull);
        expect(
          await fixture.database
              .select(fixture.database.hermesChannelBindings)
              .get(),
          isEmpty,
        );
      } finally {
        fixture.adapter.releaseResponse();
        subscription.close();
        fixture.container.dispose();
        fixture.dio.close(force: true);
        await fixture.database.close();
      }
    },
  );

  test(
    'departure rechecks terminal state after a management mutation drains',
    () async {
      for (final wireCode in ['account_deleting', 'account_deleted']) {
        const userId = 'account-one';
        final identity = LocalDataIdentity.authenticated(userId);
        final database = createTestDatabase();
        final adapter = _TerminalRelayAdapter(wireCode, terminalCreate: true);
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData('11111111-1111-4111-8111-111111111111'),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        HermesManagementRemoteOperation? operation;
        try {
          final repository = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          operation = repository.beginOperation();
          final mutation = operation.createChannel(
            gatewayId: 'gateway-one',
            displayName: 'Held',
          );
          await adapter.createStarted.future;

          final departure = container
              .read(authDepartureCoordinatorProvider)
              .prepareReversible();
          adapter.releaseCreate();
          await expectLater(
            mutation,
            throwsA(
              isA<HermesRelayTransportException>().having(
                (error) => error.code,
                'code',
                HermesRelayErrorCode.accountDeleting,
              ),
            ),
          );
          operation.close();
          operation = null;
          final resumeHandle = await departure;

          expect(adapter.listGatewayCalls, 0, reason: wireCode);
          expect(adapter.deletePushTokenCalls, 0, reason: wireCode);
          await expectLater(resumeHandle!.resume(), throwsStateError);
        } finally {
          adapter.releaseCreate();
          operation?.close();
          container.dispose();
          dio.close(force: true);
          await database.close();
        }
      }
    },
  );

  for (final terminalCase in const [
    (
      wireCode: 'account_deleting',
      lostStatus: LocalDataPartitionStatus.switching,
    ),
    (wireCode: 'account_deleted', lostStatus: LocalDataPartitionStatus.error),
  ]) {
    test(
      'held management ${terminalCase.wireCode} records the captured account '
      'during ${terminalCase.lostStatus.name}',
      () async {
        const userId = 'account-one';
        final identity = LocalDataIdentity.authenticated(userId);
        var partitionStatus = LocalDataPartitionStatus.ready;
        final database = createTestDatabase();
        final adapter = _TerminalRelayAdapter(
          terminalCase.wireCode,
          terminalCreate: true,
        );
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            supabaseReadyProvider.overrideWithValue(true),
            hermesBindingMigrationRegistryProvider.overrideWithValue(null),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://relay.example.test'),
            ),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData('11111111-1111-4111-8111-111111111111'),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
                partitionStatus: () => partitionStatus,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        HermesManagementRemoteOperation? operation;
        try {
          final repository = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          operation = repository.beginOperation();
          final mutation = operation.createChannel(
            gatewayId: 'gateway-one',
            displayName: 'Held',
          );
          await adapter.createStarted.future;

          partitionStatus = terminalCase.lostStatus;
          adapter.releaseCreate();
          Object? mutationError;
          try {
            await mutation;
          } on Object catch (error) {
            mutationError = error;
          }
          expect(
            mutationError,
            isA<HermesRelayTransportException>()
                .having(
                  (error) => error.code,
                  'code',
                  HermesRelayErrorCode.accountDeleting,
                )
                .having((error) => error.statusCode, 'statusCode', 409),
            reason: 'the original terminal transport error must survive',
          );
          operation.close();
          operation = null;
          partitionStatus = LocalDataPartitionStatus.ready;

          expect(
            container.read(hermesManagementAccessProvider),
            HermesManagementAccess.accountDeleting,
            reason: 'the captured old account must remain terminal',
          );
          expect(
            repository.beginOperation,
            throwsA(
              isA<HermesManagementRepositoryException>().having(
                (error) => error.failure,
                'failure',
                HermesManagementRepositoryFailure.accountDeleting,
              ),
            ),
          );
          expect(
            await database.select(database.hermesGatewayAccounts).get(),
            isEmpty,
          );
          expect(
            await database.select(database.hermesChannelBindings).get(),
            isEmpty,
          );

          final resumeHandle = await container
              .read(authDepartureCoordinatorProvider)
              .prepareReversible();
          await expectLater(resumeHandle!.resume(), throwsStateError);
          final requestCount = adapter.requestCount;
          container.invalidate(hermesRelaySessionProvider);
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          expect(adapter.requestCount, requestCount);
        } finally {
          partitionStatus = LocalDataPartitionStatus.ready;
          adapter.releaseCreate();
          operation?.close();
          container.dispose();
          dio.close(force: true);
          await database.close();
        }
      },
    );

    test('held messenger ${terminalCase.wireCode} records the captured account '
        'during ${terminalCase.lostStatus.name}', () async {
      const userId = 'account-one';
      final identity = LocalDataIdentity.authenticated(userId);
      var partitionStatus = LocalDataPartitionStatus.ready;
      final database = createTestDatabase();
      final rebuiltDatabase = createTestDatabase();
      final selectedDatabase = StateProvider<AppDatabase>((ref) => database);
      final adapter = _TerminalRelayAdapter(
        terminalCase.wireCode,
        terminalAction: true,
        channelCount: 4,
      );
      final dio = Dio()..httpClientAdapter = adapter;
      final relay = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _AlwaysFreshRelayAuth(),
        socketConnector: _TerminalSocketConnector(),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWith((ref) {
            return ref.watch(selectedDatabase);
          }),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData('11111111-1111-4111-8111-111111111111'),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
              partitionStatus: () => partitionStatus,
            ),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final messenger = container.read(hermesMessengerRepositoryProvider);
      final rebuiltSeed = DriftHermesMessengerRepository(rebuiltDatabase);
      await rebuiltSeed.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          gateways: [
            HermesTopologyGateway(
              gatewayId: 'gateway-one',
              channels: [
                HermesTopologyChannel(
                  channelId: '30000000-0000-4000-8000-000000000001',
                  displayName: 'Replacement helper',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      final rebuiltChannel = await rebuiltDatabase
          .select(rebuiltDatabase.hermesChannelBindings)
          .getSingle();
      await messenger.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          gateways: [
            HermesTopologyGateway(
              gatewayId: 'gateway-one',
              channels: [
                HermesTopologyChannel(
                  channelId: '30000000-0000-4000-8000-000000000001',
                  displayName: 'Terminal helper',
                  archived: false,
                ),
                HermesTopologyChannel(
                  channelId: '30000000-0000-4000-8000-000000000002',
                  displayName: 'Retry helper',
                  archived: false,
                ),
                HermesTopologyChannel(
                  channelId: '30000000-0000-4000-8000-000000000003',
                  displayName: 'Send again helper',
                  archived: false,
                ),
                HermesTopologyChannel(
                  channelId: '30000000-0000-4000-8000-000000000004',
                  displayName: 'Claim helper',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      final channels = await database
          .select(database.hermesChannelBindings)
          .get();
      final channelsById = {
        for (final channel in channels) channel.channelId: channel,
      };
      await adoptHermesRecipient(
        container.read(hermesRecoveryRepositoryProvider),
        'gateway-one',
      );
      final foreground = await prepareHermesSend(
        container,
        channelsById['30000000-0000-4000-8000-000000000001']!.conversationId,
        callerIsCurrent: () => true,
      );
      final terminalMessage = await foreground.queue(
        () => messenger.queueText(
          conversationId: channelsById['30000000-0000-4000-8000-000000000001']!
              .conversationId,
          text: 'held terminal messenger request',
        ),
      );
      final retryMessage = await messenger.queueText(
        conversationId: channelsById['30000000-0000-4000-8000-000000000002']!
            .conversationId,
        text: 'failed message cannot be retried',
      );
      final sendAgainMessage = await messenger.queueText(
        conversationId: channelsById['30000000-0000-4000-8000-000000000003']!
            .conversationId,
        text: 'review message cannot be sent again',
      );
      final claimMessage = await messenger.queueText(
        conversationId: channelsById['30000000-0000-4000-8000-000000000004']!
            .conversationId,
        text: 'future backoff cannot be claimed',
      );
      final bindings = await database
          .select(database.hermesMessageBindings)
          .get();
      final outboxRows = await database
          .select(database.hermesOutboxItems)
          .get();
      final outboxByMessageId = {
        for (final item in outboxRows)
          bindings
                  .singleWhere((binding) => binding.id == item.messageBindingId)
                  .localMessageId:
              item,
      };
      await (database.update(database.hermesOutboxItems)..where(
            (item) => item.id.equals(
              outboxByMessageId[retryMessage.localMessageId]!.id,
            ),
          ))
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.failed),
            ),
          );
      await (database.update(database.hermesOutboxItems)..where(
            (item) => item.id.equals(
              outboxByMessageId[sendAgainMessage.localMessageId]!.id,
            ),
          ))
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.needsReview),
              firstAttemptAt: Value(DateTime.utc(2026, 9, 7)),
            ),
          );
      await (database.update(database.hermesOutboxItems)..where(
            (item) => item.id.equals(
              outboxByMessageId[claimMessage.localMessageId]!.id,
            ),
          ))
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.backoff),
              firstAttemptAt: Value(DateTime.now()),
              nextAttemptAt: Value(DateTime.now().add(const Duration(days: 1))),
            ),
          );
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      HermesRelaySession? session;
      try {
        session = await container.read(hermesRelaySessionProvider.future);
        expect(session, isNotNull);
        await adapter.actionStarted.future;

        partitionStatus = terminalCase.lostStatus;
        adapter.releaseAction();
        await session!.waitForIdle();
        partitionStatus = LocalDataPartitionStatus.ready;

        expect(
          container.read(hermesManagementAccessProvider),
          HermesManagementAccess.accountDeleting,
          reason: 'the session must mark its captured account first',
        );
        expect(
          (await database.select(database.hermesGatewayAccounts).getSingle())
              .availability,
          HermesGatewayAvailability.available,
          reason: 'ownership loss must fence the old database write',
        );
        final blockedRows = await database
            .select(database.hermesOutboxItems)
            .get();
        expect(
          blockedRows
              .singleWhere(
                (item) =>
                    item.id ==
                    outboxByMessageId[terminalMessage.localMessageId]!.id,
              )
              .state,
          HermesOutboxState.attempting,
        );
        final messageCount =
            (await database.select(database.messages).get()).length;
        final outboxCount =
            (await database.select(database.hermesOutboxItems).get()).length;
        final beforeAdmission = {
          for (final item in blockedRows)
            item.id: (item.state, item.attemptFence, item.retryCount),
        };
        await expectLater(
          Future.sync(
            () => messenger.queueText(
              conversationId:
                  channelsById['30000000-0000-4000-8000-000000000001']!
                      .conversationId,
              text: 'terminal account cannot queue after ready returns',
            ),
          ),
          throwsA(
            isA<HermesMessengerException>().having(
              (error) => error.reason,
              'reason',
              HermesMessengerFailure.channelUnavailable,
            ),
          ),
        );
        await expectLater(
          Future.sync(
            () => messenger.retryMessage(retryMessage.localMessageId),
          ),
          throwsA(
            isA<HermesMessengerException>().having(
              (error) => error.reason,
              'reason',
              HermesMessengerFailure.channelUnavailable,
            ),
          ),
        );
        await expectLater(
          Future.sync(
            () => messenger.sendMessageAgainAsNew(
              sendAgainMessage.localMessageId,
            ),
          ),
          throwsA(
            isA<HermesMessengerException>().having(
              (error) => error.reason,
              'reason',
              HermesMessengerFailure.channelUnavailable,
            ),
          ),
        );
        expect(
          (await messenger.claimEligibleOutboxAttempts('gateway-one')).attempts,
          isEmpty,
        );
        expect(
          (await database.select(database.messages).get()).length,
          messageCount,
        );
        expect(
          (await database.select(database.hermesOutboxItems).get()).length,
          outboxCount,
        );
        expect({
          for (final item
              in await database.select(database.hermesOutboxItems).get())
            item.id: (item.state, item.attemptFence, item.retryCount),
        }, beforeAdmission);
        expect(
          container.read(hermesMessengerRepositoryProvider),
          same(messenger),
        );
        container.read(selectedDatabase.notifier).state = rebuiltDatabase;
        await Future<void>.delayed(Duration.zero);
        final rebuiltMessenger = container.read(
          hermesMessengerRepositoryProvider,
        );
        expect(rebuiltMessenger, isNot(same(messenger)));
        final replacementMessageCount =
            (await rebuiltDatabase.select(rebuiltDatabase.messages).get())
                .length;
        final replacementOutboxCount =
            (await rebuiltDatabase
                    .select(rebuiltDatabase.hermesOutboxItems)
                    .get())
                .length;
        final replacementGatewayBefore = await rebuiltDatabase
            .select(rebuiltDatabase.hermesGatewayAccounts)
            .getSingle();
        final replacementChannelBefore = await rebuiltDatabase
            .select(rebuiltDatabase.hermesChannelBindings)
            .getSingle();
        await expectLater(
          Future.sync(
            () => rebuiltMessenger.queueText(
              conversationId: rebuiltChannel.conversationId,
              text: 'a repository rebuild cannot reopen admission',
            ),
          ),
          throwsA(
            isA<HermesMessengerException>().having(
              (error) => error.reason,
              'reason',
              HermesMessengerFailure.channelUnavailable,
            ),
          ),
        );
        expect(
          (await rebuiltDatabase.select(rebuiltDatabase.messages).get()).length,
          replacementMessageCount,
        );
        expect(
          (await rebuiltDatabase
                  .select(rebuiltDatabase.hermesOutboxItems)
                  .get())
              .length,
          replacementOutboxCount,
        );
        expect(
          await rebuiltDatabase
              .select(rebuiltDatabase.hermesGatewayAccounts)
              .getSingle(),
          replacementGatewayBefore,
        );
        expect(
          await rebuiltDatabase
              .select(rebuiltDatabase.hermesChannelBindings)
              .getSingle(),
          replacementChannelBefore,
        );
        final requestCount = adapter.requestCount;
        container.invalidate(hermesRelaySessionProvider);
        expect(await container.read(hermesRelaySessionProvider.future), isNull);
        expect(adapter.requestCount, requestCount);
        final resumeHandle = await container
            .read(authDepartureCoordinatorProvider)
            .prepareReversible();
        await expectLater(resumeHandle!.resume(), throwsStateError);
      } finally {
        partitionStatus = LocalDataPartitionStatus.ready;
        adapter.releaseAction();
        if (session != null) {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        }
        subscription.close();
        container.dispose();
        dio.close(force: true);
        await database.close();
        await rebuiltDatabase.close();
      }
    });
  }

  test(
    'departure does not attempt remote push deletion or create terminal state',
    () async {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      final identity = LocalDataIdentity.authenticated(userId);
      final relay = _StartupRelay(
        failFirstNetwork: false,
        gateways: const [
          HermesRelayGateway(gatewayId: 'gateway-1', active: true),
          HermesRelayGateway(gatewayId: 'gateway-2', active: true),
        ],
        deletePushErrorGatewayId: 'gateway-1',
      );
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(deviceId),
          ),
          hermesMessengerRepositoryProvider.overrideWithValue(
            _EmptyRepository(),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final sessionSubscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(sessionSubscription.close);
      expect(await container.read(hermesRelaySessionProvider.future), isNull);

      final resumeHandle = await container
          .read(authDepartureCoordinatorProvider)
          .prepareReversible();

      expect(relay.listGatewayCalls, 0);
      expect(relay.deletedPushTokens, isEmpty);
      await resumeHandle!.resume();
    },
  );

  for (final wireCode in ['account_deleting', 'account_deleted']) {
    test(
      'departure avoids $wireCode push cleanup when the partition changes',
      () async {
        const userId = 'account-one';
        final identity = LocalDataIdentity.authenticated(userId);
        var partitionStatus = LocalDataPartitionStatus.ready;
        final adapter = _TerminalRelayAdapter(
          wireCode,
          terminalDeletePush: true,
          gatewayCount: 2,
        );
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = ProviderContainer(
          overrides: [
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData('11111111-1111-4111-8111-111111111111'),
            ),
            hermesMessengerRepositoryProvider.overrideWithValue(
              _EmptyRepository(),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
                partitionStatus: () => partitionStatus,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.offline),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        final subscription = container.listen(
          hermesRelaySessionProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        try {
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          final preparation = container
              .read(authDepartureCoordinatorProvider)
              .prepareReversible();
          partitionStatus = LocalDataPartitionStatus.error;
          adapter.releaseDeletePush();

          final settled = await Future.any([
            preparation.then((_) => true),
            Future<bool>.delayed(
              const Duration(milliseconds: 250),
              () => false,
            ),
          ]);
          expect(
            settled,
            isTrue,
            reason: 'the returned cleanup future must settle',
          );
          expect(adapter.deletePushTokenCalls, 0);
          final resumeHandle = await preparation;
          await resumeHandle!.resume();
          expect(adapter.requestCount, 0);
        } finally {
          partitionStatus = LocalDataPartitionStatus.ready;
          adapter.releaseDeletePush();
          subscription.close();
          container.dispose();
          dio.close(force: true);
        }
      },
    );
  }

  test(
    'terminal wire codes stop the account and drain admitted work',
    () async {
      for (final wireCode in ['account_deleting', 'account_deleted']) {
        const userId = 'account-one';
        const deviceId = '11111111-1111-4111-8111-111111111111';
        final identity = LocalDataIdentity.authenticated(userId);
        final database = createTestDatabase();
        final adapter = _TerminalRelayAdapter(wireCode);
        final sockets = _TerminalSocketConnector();
        final pushTokens = _ControllablePushTokenSource();
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: sockets,
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            supabaseReadyProvider.overrideWithValue(true),
            hermesBindingMigrationRegistryProvider.overrideWithValue(null),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://relay.example.test'),
            ),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData(deviceId),
            ),
            hermesPushTokenSourceProvider.overrideWithValue(pushTokens),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        final sessionSubscription = container.listen(
          hermesRelaySessionProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        final controllerSubscription = container.listen(
          hermesManagementControllerProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        HermesManagementRemoteOperation? admittedOperation;
        try {
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNotNull,
            reason: wireCode,
          );
          expect(
            container.read(hermesManagementAccessProvider),
            HermesManagementAccess.ready,
            reason: wireCode,
          );

          final repository = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          admittedOperation = repository.beginOperation();
          final admittedMutation = admittedOperation.createChannel(
            gatewayId: 'gateway-one',
            displayName: 'Held',
          );
          await adapter.createStarted.future;
          final gatewayListsBeforeTerminal = adapter.listGatewayCalls;

          final terminalResult = await container
              .read(hermesManagementControllerProvider.notifier)
              .issueEnrollmentCode();

          expect(
            terminalResult.problem,
            HermesManagementProblem.accountDeleting,
            reason: wireCode,
          );
          expect(
            adapter.listGatewayCalls,
            gatewayListsBeforeTerminal,
            reason: '$wireCode started a follow-up topology request',
          );
          await _eventually(
            () =>
                container.read(hermesManagementAccessProvider) ==
                HermesManagementAccess.accountDeleting,
          );
          await _eventually(() => sockets.closedSocketCount == 1);
          final pushCallsAfterTerminal = adapter.putPushTokenCalls;

          final requestCountAfterTerminal = adapter.requestCount;
          final blockedRefresh = await container
              .read(hermesManagementControllerProvider.notifier)
              .refresh();
          expect(blockedRefresh.outcome, HermesManagementOutcome.blocked);
          expect(
            blockedRefresh.problem,
            HermesManagementProblem.accountDeleting,
          );
          expect(adapter.requestCount, requestCountAfterTerminal);
          expect(
            repository.beginOperation,
            throwsA(
              isA<HermesManagementRepositoryException>().having(
                (error) => error.failure,
                'failure',
                HermesManagementRepositoryFailure.accountDeleting,
              ),
            ),
          );

          pushTokens.emit(
            const HermesPushToken(HermesPushProvider.fcm, 'replacement-token'),
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
          expect(adapter.putPushTokenCalls, pushCallsAfterTerminal);

          final conversationId =
              (await database
                      .select(database.hermesChannelBindings)
                      .getSingle())
                  .conversationId;
          final deliveryCallsAfterTerminal = adapter.submitActionCalls;
          final messageCountBeforeQueue =
              (await database.select(database.messages).get()).length;
          final outboxCountBeforeQueue =
              (await database.select(database.hermesOutboxItems).get()).length;
          await expectLater(
            Future.sync(
              () => container
                  .read(hermesMessengerRepositoryProvider)
                  .queueText(
                    conversationId: conversationId,
                    text: 'must not enter a terminal account',
                  ),
            ),
            throwsA(
              isA<HermesMessengerException>().having(
                (error) => error.reason,
                'reason',
                HermesMessengerFailure.channelUnavailable,
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
          expect(adapter.submitActionCalls, deliveryCallsAfterTerminal);
          expect(
            (await database.select(database.messages).get()).length,
            messageCountBeforeQueue,
          );
          expect(
            (await database.select(database.hermesOutboxItems).get()).length,
            outboxCountBeforeQueue,
          );

          var preparationFinished = false;
          final resumeHandleFuture = container
              .read(authDepartureCoordinatorProvider)
              .prepareReversible();
          unawaited(resumeHandleFuture.then((_) => preparationFinished = true));
          await Future<void>.delayed(Duration.zero);
          expect(preparationFinished, isFalse);

          final admittedExpectation = expectLater(
            admittedMutation,
            throwsA(
              isA<HermesManagementResponseWithoutAuthority>()
                  .having(
                    (error) => error.failure,
                    'failure',
                    HermesManagementRepositoryFailure.accountDeleting,
                  )
                  .having(
                    (error) => error.response,
                    'response',
                    isA<HermesRemoteManagementChannel>(),
                  ),
            ),
          );
          adapter.releaseCreate();
          await admittedExpectation;
          admittedOperation.close();
          admittedOperation = null;
          final resumeHandle = await resumeHandleFuture;
          expect(adapter.requestCount, requestCountAfterTerminal);
          await expectLater(resumeHandle!.resume(), throwsStateError);
          expect(
            container.read(hermesManagementAccessProvider),
            HermesManagementAccess.accountDeleting,
          );

          container.invalidate(hermesRelayLocalDeviceIdProvider);
          container.invalidate(hermesRelaySessionProvider);
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          expect(adapter.requestCount, requestCountAfterTerminal);
          expect(sockets.connectCalls, 1);
        } finally {
          adapter.releaseCreate();
          admittedOperation?.close();
          await pushTokens.close();
          controllerSubscription.close();
          sessionSubscription.close();
          container.dispose();
          dio.close(force: true);
          await database.close();
        }
      }
    },
  );

  test(
    'management terminal lets its held messenger acceptance finish',
    () async {
      for (final wireCode in ['account_deleting', 'account_deleted']) {
        const userId = 'account-one';
        const deviceId = '11111111-1111-4111-8111-111111111111';
        final identity = LocalDataIdentity.authenticated(userId);
        final database = createTestDatabase();
        final adapter = _TerminalRelayAdapter(
          wireCode,
          holdAcceptedAction: true,
        );
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            supabaseReadyProvider.overrideWithValue(true),
            hermesBindingMigrationRegistryProvider.overrideWithValue(null),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://relay.example.test'),
            ),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData(deviceId),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        final sessionSubscription = container.listen(
          hermesRelaySessionProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        final controllerSubscription = container.listen(
          hermesManagementControllerProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        HermesRelaySession? session;
        try {
          session = await container.read(hermesRelaySessionProvider.future);
          final channel = await database
              .select(database.hermesChannelBindings)
              .getSingle();
          final foreground = await prepareHermesSend(
            container,
            channel.conversationId,
            callerIsCurrent: () => true,
          );
          final queued = await foreground.queue(
            () => container
                .read(hermesMessengerRepositoryProvider)
                .queueText(
                  conversationId: channel.conversationId,
                  text: 'management terminal keeps the admitted send',
                ),
          );
          await adapter.actionStarted.future;
          final bindingBefore =
              await (database.select(database.hermesMessageBindings)..where(
                    (binding) =>
                        binding.localMessageId.equals(queued.localMessageId),
                  ))
                  .getSingle();
          final outboxBefore =
              await (database.select(database.hermesOutboxItems)..where(
                    (item) => item.messageBindingId.equals(bindingBefore.id),
                  ))
                  .getSingle();
          expect(outboxBefore.state, HermesOutboxState.attempting);

          final terminal = await container
              .read(hermesManagementControllerProvider.notifier)
              .issueEnrollmentCode();
          expect(terminal.problem, HermesManagementProblem.accountDeleting);
          await _eventually(
            () =>
                container.read(hermesManagementAccessProvider) ==
                HermesManagementAccess.accountDeleting,
          );
          expect(container.read(localDataIdentityProvider), identity);
          final requestsAfterTerminal = adapter.requestCount;

          adapter.releaseAction();
          await session!.dispose(cause: HermesSocketRetireCause.lifecycle);

          final sent = (await database.select(database.messages).get())
              .singleWhere((message) => message.id == queued.localMessageId);
          final bindingAfter =
              await (database.select(database.hermesMessageBindings)..where(
                    (binding) =>
                        binding.localMessageId.equals(queued.localMessageId),
                  ))
                  .getSingle();
          expect(sent.status, MessageStatus.sent, reason: wireCode);
          expect(bindingAfter.clientMessageId, queued.clientMessageId);
          expect(bindingAfter.relayMessageId, queued.clientMessageId);
          expect(bindingAfter.eventId, 'outbox-event-1');
          expect(bindingAfter.sequence, 2);
          expect(
            await (database.select(database.hermesOutboxItems)
                  ..where((item) => item.id.equals(outboxBefore.id)))
                .getSingleOrNull(),
            isNull,
          );
          expect(adapter.submitActionCalls, 1);
          expect(adapter.requestCount, requestsAfterTerminal);

          final messageCount =
              (await database.select(database.messages).get()).length;
          await expectLater(
            Future.sync(
              () => container
                  .read(hermesMessengerRepositoryProvider)
                  .queueText(
                    conversationId: channel.conversationId,
                    text: 'terminal account cannot reopen sends',
                  ),
            ),
            throwsA(
              isA<HermesMessengerException>().having(
                (error) => error.reason,
                'reason',
                HermesMessengerFailure.channelUnavailable,
              ),
            ),
          );
          expect(
            (await database.select(database.messages).get()).length,
            messageCount,
          );
          expect(adapter.submitActionCalls, 1);
        } finally {
          adapter.releaseAction();
          if (session != null) {
            await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          }
          controllerSubscription.close();
          sessionSubscription.close();
          container.dispose();
          dio.close(force: true);
          await database.close();
        }
      }
    },
  );

  test(
    'management auth after terminal fences a held messenger acceptance',
    () async {
      for (final statusCode in [401, 403]) {
        const userId = 'account-one';
        const deviceId = '11111111-1111-4111-8111-111111111111';
        final identity = LocalDataIdentity.authenticated(userId);
        final database = createTestDatabase();
        final adapter = _TerminalRelayAdapter(
          'account_deleting',
          holdAcceptedAction: true,
          createStatusCode: statusCode,
        );
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            supabaseReadyProvider.overrideWithValue(true),
            hermesBindingMigrationRegistryProvider.overrideWithValue(null),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://relay.example.test'),
            ),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData(deviceId),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        final sessionSubscription = container.listen(
          hermesRelaySessionProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        final controllerSubscription = container.listen(
          hermesManagementControllerProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        HermesRelaySession? session;
        HermesManagementRemoteOperation? operation;
        try {
          session = await container.read(hermesRelaySessionProvider.future);
          final channel = await database
              .select(database.hermesChannelBindings)
              .getSingle();
          final messenger = container.read(hermesMessengerRepositoryProvider);
          final foreground = await prepareHermesSend(
            container,
            channel.conversationId,
            callerIsCurrent: () => true,
          );
          final queued = await foreground.queue(
            () => messenger.queueText(
              conversationId: channel.conversationId,
              text: 'held acceptance must see management auth',
            ),
          );
          await adapter.actionStarted.future;

          operation = container
              .read(hermesManagementRemoteRepositoryProvider)!
              .beginOperation();
          final create = operation.createChannel(
            gatewayId: 'gateway-one',
            displayName: 'Held auth',
          );
          await adapter.createStarted.future;

          final terminal = await container
              .read(hermesManagementControllerProvider.notifier)
              .issueEnrollmentCode();
          expect(terminal.problem, HermesManagementProblem.accountDeleting);
          await _eventually(
            () =>
                container.read(hermesManagementAccessProvider) ==
                HermesManagementAccess.accountDeleting,
          );

          adapter.releaseCreate();
          await expectLater(
            create,
            throwsA(
              isA<HermesRelayTransportException>().having(
                (error) => error.statusCode,
                'statusCode',
                statusCode,
              ),
            ),
          );
          operation.close();
          operation = null;
          adapter.releaseAction();
          await session!.dispose(cause: HermesSocketRetireCause.lifecycle);

          expect(adapter.submitActionCalls, 1);
          expect(
            adapter.requests
                .where(
                  (request) =>
                      request.method == 'POST' &&
                      request.uri.path.endsWith('/channels'),
                )
                .length,
            1,
          );
          expect(
            (await database.select(database.messages).get())
                .singleWhere((message) => message.id == queued.localMessageId)
                .status,
            MessageStatus.sending,
            reason:
                'management HTTP $statusCode must fence the late acceptance',
          );
          expect(
            await database.select(database.hermesOutboxItems).get(),
            isNotEmpty,
          );
        } finally {
          adapter.releaseCreate();
          adapter.releaseAction();
          operation?.close();
          if (session != null) {
            await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          }
          sessionSubscription.close();
          controllerSubscription.close();
          container.dispose();
          dio.close(force: true);
          await database.close();
        }
      }
    },
  );

  test(
    'management terminal and auth fence held prompt acceptance publication',
    () async {
      const cases = [
        (name: 'terminal', statusCode: null),
        (name: 'HTTP 401', statusCode: 401),
        (name: 'HTTP 403', statusCode: 403),
      ];
      for (final testCase in cases) {
        const userId = 'account-one';
        const deviceId = '11111111-1111-4111-8111-111111111111';
        final identity = LocalDataIdentity.authenticated(userId);
        final database = createTestDatabase();
        final adapter = _TerminalRelayAdapter(
          'account_deleting',
          holdAcceptedAction: true,
          createStatusCode: testCase.statusCode,
          controls: true,
        );
        final dio = Dio()..httpClientAdapter = adapter;
        final relay = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: dio,
          auth: _AlwaysFreshRelayAuth(),
          socketConnector: _TerminalSocketConnector(),
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            supabaseReadyProvider.overrideWithValue(true),
            hermesBindingMigrationRegistryProvider.overrideWithValue(null),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://relay.example.test'),
            ),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData(deviceId),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        final sessionSubscription = container.listen(
          hermesRelaySessionProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        final controllerSubscription = container.listen(
          hermesManagementControllerProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        HermesRelaySession? session;
        HermesManagementRemoteOperation? operation;
        try {
          session = await container.read(hermesRelaySessionProvider.future);
          await session!.waitForIdle();
          final messenger = container.read(hermesMessengerRepositoryProvider);
          final messageId = await _seedProviderPrompt(messenger, database);
          final promptMessage = await (database.select(
            database.messages,
          )..where((row) => row.id.equals(messageId))).getSingle();
          final foreground = await prepareHermesSend(
            container,
            promptMessage.conversationId,
            callerIsCurrent: () => true,
          );
          final answering = foreground.dispatch(
            () => container
                .read(hermesRelayInteractionsProvider)
                .answerPrompt(
                  promptLocalMessageId: messageId,
                  optionId: 'once',
                ),
          );
          await adapter.actionStarted.future;

          if (testCase.statusCode == null) {
            final terminal = await container
                .read(hermesManagementControllerProvider.notifier)
                .issueEnrollmentCode();
            expect(
              terminal.problem,
              HermesManagementProblem.accountDeleting,
              reason: testCase.name,
            );
          } else {
            operation = container
                .read(hermesManagementRemoteRepositoryProvider)!
                .beginOperation();
            final create = operation.createChannel(
              gatewayId: 'gateway-one',
              displayName: 'Fence prompt',
            );
            await adapter.createStarted.future;
            adapter.releaseCreate();
            await expectLater(
              create,
              throwsA(
                isA<HermesRelayTransportException>().having(
                  (error) => error.statusCode,
                  'statusCode',
                  testCase.statusCode,
                ),
              ),
            );
            operation.close();
            operation = null;
          }

          adapter.releaseAction();
          final result = await answering.timeout(const Duration(seconds: 1));
          expect(
            result.state,
            HermesPromptAnswerActionState.submitted,
            reason: testCase.name,
          );
          final prompt = await database
              .select(database.hermesMessagePromptStates)
              .getSingle();
          expect(
            prompt.pendingAnswerId,
            result.answerId,
            reason: testCase.name,
          );
          expect(
            prompt.pendingState,
            HermesStoredPromptPendingState.sending,
            reason: testCase.name,
          );
        } finally {
          adapter.releaseCreate();
          adapter.releaseAction();
          operation?.close();
          if (session != null) {
            await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          }
          controllerSubscription.close();
          sessionSubscription.close();
          container.dispose();
          dio.close(force: true);
          await database.close();
        }
      }
    },
  );

  test(
    'held management terminal closes offline admission without a session',
    () async {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      final identity = LocalDataIdentity.authenticated(userId);
      final database = createTestDatabase();
      final network = StateProvider<NetworkStatus>(
        (ref) => NetworkStatus.online,
      );
      final adapter = _TerminalRelayAdapter(
        'account_deleted',
        holdEnrollment: true,
      );
      final dio = Dio()..httpClientAdapter = adapter;
      final relay = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio,
        auth: _AlwaysFreshRelayAuth(),
        socketConnector: _TerminalSocketConnector(),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(deviceId),
          ),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWith((ref) => ref.watch(network)),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final messenger = container.read(hermesMessengerRepositoryProvider);
      await messenger.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: deviceId,
          gateways: [
            HermesTopologyGateway(
              gatewayId: 'gateway-one',
              channels: [
                HermesTopologyChannel(
                  channelId: '30000000-0000-4000-8000-000000000001',
                  displayName: 'Offline helper',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      final controllerSubscription = container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        final terminal = container
            .read(hermesManagementControllerProvider.notifier)
            .issueEnrollmentCode();
        await adapter.enrollmentStarted.future;
        container.read(network.notifier).state = NetworkStatus.offline;
        adapter.releaseEnrollment();

        final result = await terminal;
        expect(result.problem, HermesManagementProblem.accountDeleting);
        final channel = await database
            .select(database.hermesChannelBindings)
            .getSingle();
        final messageCount =
            (await database.select(database.messages).get()).length;
        final outboxCount =
            (await database.select(database.hermesOutboxItems).get()).length;
        await expectLater(
          Future.sync(
            () => messenger.queueText(
              conversationId: channel.conversationId,
              text: 'offline terminal account stays closed',
            ),
          ),
          throwsA(isA<HermesMessengerException>()),
        );
        expect(
          (await database.select(database.hermesGatewayAccounts).getSingle())
              .availability,
          HermesGatewayAvailability.available,
        );
        expect(
          (await database.select(database.messages).get()).length,
          messageCount,
        );
        expect(
          (await database.select(database.hermesOutboxItems).get()).length,
          outboxCount,
        );
      } finally {
        adapter.releaseEnrollment();
        controllerSubscription.close();
        container.dispose();
        dio.close(force: true);
        await database.close();
      }
    },
  );

  test(
    'messenger terminal drains both gateways and keeps local delivery truth',
    () async {
      const userId = 'account-one';
      const deviceId = '11111111-1111-4111-8111-111111111111';
      const generation = '22222222-2222-4222-8222-222222222222';
      final identity = LocalDataIdentity.authenticated(userId);
      final database = createTestDatabase();
      final relay = _ProviderAccountTerminalRelay();
      final pushTokens = _ControllablePushTokenSource();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWithValue(_user(userId)),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData(deviceId),
          ),
          hermesPushTokenSourceProvider.overrideWithValue(pushTokens),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => userId,
            ),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final subscription = container.listen(
        hermesRelaySessionProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        final session = await container.read(hermesRelaySessionProvider.future);
        expect(session, isNotNull);
        await session!.waitForIdle();
        expect(relay.sockets, hasLength(2));

        final messenger = container.read(hermesMessengerRepositoryProvider);
        final recovery = container.read(hermesRecoveryRepositoryProvider);
        var recoverySnapshot = await recovery.loadGatewayRecovery('gateway-1');
        recoverySnapshot = await recovery.adoptRecipient(
          HermesRecipientAdoption(
            gatewayId: 'gateway-1',
            registeredRecipientId: deviceId,
            registeredDeviceGeneration: generation,
            protocol: HermesRecipientProtocol.version2,
            expectedStoredEpoch: HermesStoredRecipientEpoch(
              recipientId: recoverySnapshot!.recipientId,
              deviceGeneration: recoverySnapshot.deviceGeneration,
            ),
          ),
        );
        recoverySnapshot = await recovery.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: recoverySnapshot.fence,
            requestedAfterCursor: 0,
            nextCursor: 1,
            events: [
              HermesRemoteEvent(
                kind: HermesRemoteEventKind.message,
                channelId: 'channel-1',
                eventId: 'kept-event',
                relayMessageId: 'kept-message',
                sequence: 1,
                direction: HermesMessageDirection.inbound,
                text: 'kept local transcript',
                createdAt: DateTime.utc(2026, 9, 7),
              ),
            ],
          ),
        );
        recoverySnapshot = await recovery.confirmExactAcknowledgement(
          recoverySnapshot.fence,
          acknowledgedCursor: 1,
        );
        recoverySnapshot = await recovery.persistNormalGap(
          HermesRecoveryGapPage(
            fence: recoverySnapshot.fence,
            fromExclusive: 1,
            throughCursor: 3,
          ),
        );

        final channels = await database
            .select(database.hermesChannelBindings)
            .get();
        final acceptedChannel = channels.singleWhere(
          (channel) => channel.channelId == 'channel-1',
        );
        final terminalChannel = channels.singleWhere(
          (channel) => channel.channelId == 'channel-2',
        );
        final accepted = await messenger.queueText(
          conversationId: acceptedChannel.conversationId,
          text: 'known late acceptance',
        );
        await relay.acceptedSubmitStarted.future;
        final terminal = await messenger.queueText(
          conversationId: terminalChannel.conversationId,
          text: 'terminal request keeps its id',
        );
        await relay.terminalSubmitStarted.future;

        final departure = container
            .read(authDepartureCoordinatorProvider)
            .prepareReversible();
        relay.releaseTerminalSubmit();
        await _eventually(
          () =>
              container.read(hermesManagementAccessProvider) ==
              HermesManagementAccess.accountDeleting,
        );
        relay.releaseAcceptedSubmit();
        final resumeHandle = await departure;
        await session.waitForIdle();

        final gateways = await database
            .select(database.hermesGatewayAccounts)
            .get();
        expect(
          gateways.map((gateway) => gateway.availability),
          everyElement(HermesGatewayAvailability.unavailable),
        );
        expect(relay.sockets.every((socket) => socket.isClosed), isTrue);
        final messages = await database.select(database.messages).get();
        expect(
          messages
              .singleWhere((message) => message.id == accepted.localMessageId)
              .status,
          MessageStatus.sent,
        );
        expect(
          messages.map((message) => message.content),
          contains('kept local transcript'),
        );
        final terminalBinding =
            await (database.select(database.hermesMessageBindings)..where(
                  (binding) =>
                      binding.localMessageId.equals(terminal.localMessageId),
                ))
                .getSingle();
        expect(terminalBinding.clientMessageId, terminal.clientMessageId);
        final afterRecovery = await recovery.loadGatewayRecovery('gateway-1');
        expect(
          (
            afterRecovery!.receiveCursor,
            afterRecovery.acknowledgedCursor,
            afterRecovery.historyGaps.single.fromExclusive,
            afterRecovery.historyGaps.single.throughCursor,
          ),
          (3, 1, 1, 3),
        );

        final callsAfterDrain = relay.networkCalls;
        pushTokens.emit(
          const HermesPushToken(HermesPushProvider.fcm, 'replacement-token'),
        );
        await expectLater(
          Future.sync(
            () => messenger.queueText(
              conversationId: terminalChannel.conversationId,
              text: 'must be blocked locally',
            ),
          ),
          throwsA(isA<HermesMessengerException>()),
        );
        container.invalidate(hermesRelaySessionProvider);
        expect(await container.read(hermesRelaySessionProvider.future), isNull);
        await Future<void>.delayed(Duration.zero);

        expect(relay.networkCalls, callsAfterDrain);
        expect(
          container
              .read(hermesManagementRemoteRepositoryProvider)!
              .beginOperation,
          throwsA(
            isA<HermesManagementRepositoryException>().having(
              (error) => error.failure,
              'failure',
              HermesManagementRepositoryFailure.accountDeleting,
            ),
          ),
        );
        await expectLater(resumeHandle!.resume(), throwsStateError);
      } finally {
        relay.releaseTerminalSubmit();
        relay.releaseAcceptedSubmit();
        await pushTokens.close();
        subscription.close();
        container.dispose();
        await database.close();
      }
    },
  );

  test('late old-account terminal reply leaves the successor ready', () async {
    const firstUserId = 'account-one';
    const secondUserId = 'account-two';
    final firstIdentity = LocalDataIdentity.authenticated(firstUserId);
    final secondIdentity = LocalDataIdentity.authenticated(secondUserId);
    final activeUserId = StateProvider<String>((ref) => firstUserId);
    final activeGuard = StateProvider<SyncIdentityGuard>(
      (ref) => SyncIdentityGuard(
        identity: firstIdentity,
        currentSupabaseUserId: () => firstUserId,
      ),
    );
    final database = createTestDatabase();
    final relay = _ManagementRelay(
      holdFirstEnrollment: true,
      enrollmentFailure: const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        supabaseReadyProvider.overrideWithValue(true),
        hermesBindingMigrationRegistryProvider.overrideWithValue(null),
        currentUserProvider.overrideWith(
          (ref) => _user(ref.watch(activeUserId)),
        ),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://relay.example.test'),
        ),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        syncIdentityGuardProvider.overrideWith((ref) => ref.watch(activeGuard)),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(firstIdentity);
    HermesManagementRemoteOperation? firstOperation;
    try {
      final firstRepository = container.read(
        hermesManagementRemoteRepositoryProvider,
      )!;
      firstOperation = firstRepository.beginOperation();
      final lateTerminal = firstOperation.issueEnrollmentCode();
      await relay.enrollmentStarted.future;

      relay.enrollmentFailure = null;
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(secondIdentity);
      container.read(activeUserId.notifier).state = secondUserId;
      container.read(activeGuard.notifier).state = SyncIdentityGuard(
        identity: secondIdentity,
        currentSupabaseUserId: () => secondUserId,
      );
      container.invalidate(localDataPartitionControllerProvider);
      await _eventually(
        () =>
            container.read(hermesManagementAccessProvider) ==
            HermesManagementAccess.ready,
      );

      final secondRepository = container.read(
        hermesManagementRemoteRepositoryProvider,
      )!;
      final secondOperation = secondRepository.beginOperation();
      final code = await secondOperation.issueEnrollmentCode();
      secondOperation.close();
      expect(code.code, 'opaque-code');

      final lateExpectation = expectLater(
        lateTerminal,
        throwsA(
          isA<HermesRelayTransportException>().having(
            (error) => error.code,
            'code',
            HermesRelayErrorCode.accountDeleting,
          ),
        ),
      );
      relay.releaseEnrollment();
      await lateExpectation;
      firstOperation.close();
      firstOperation = null;
      await Future<void>.delayed(Duration.zero);

      expect(
        container.read(hermesManagementAccessProvider),
        HermesManagementAccess.ready,
      );
      secondRepository.beginOperation().close();
    } finally {
      relay.releaseEnrollment();
      firstOperation?.close();
      container.dispose();
      await database.close();
    }
  });

  test(
    'late old management auth leaves a new database successor usable',
    () async {
      const firstUserId = 'account-one';
      const secondUserId = 'account-two';
      final firstIdentity = LocalDataIdentity.authenticated(firstUserId);
      final secondIdentity = LocalDataIdentity.authenticated(secondUserId);
      final firstDatabase = createTestDatabase();
      final secondDatabase = createTestDatabase();
      final activeUser = StateProvider<String>((ref) => firstUserId);
      final activeDatabase = StateProvider<AppDatabase>((ref) => firstDatabase);
      final activeGuard = StateProvider<SyncIdentityGuard>(
        (ref) => SyncIdentityGuard(
          identity: firstIdentity,
          currentSupabaseUserId: () => firstUserId,
        ),
      );
      final relay = _ManagementRelay(
        holdFirstEnrollment: true,
        enrollmentFailure: const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 403,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWith((ref) => ref.watch(activeDatabase)),
          supabaseReadyProvider.overrideWithValue(true),
          hermesBindingMigrationRegistryProvider.overrideWithValue(null),
          currentUserProvider.overrideWith(
            (ref) => _user(ref.watch(activeUser)),
          ),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://relay.example.test'),
          ),
          hermesRelayClientProvider.overrideWithValue(relay),
          hermesRelayLocalDeviceIdProvider.overrideWithValue(
            const AsyncData('11111111-1111-4111-8111-111111111111'),
          ),
          syncIdentityGuardProvider.overrideWith(
            (ref) => ref.watch(activeGuard),
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(firstIdentity);
      HermesManagementRemoteOperation? oldOperation;
      try {
        oldOperation = container
            .read(hermesManagementRemoteRepositoryProvider)!
            .beginOperation();
        final oldAuth = oldOperation.issueEnrollmentCode();
        await relay.enrollmentStarted.future;

        relay.enrollmentFailure = null;
        container.read(activeDatabase.notifier).state = secondDatabase;
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(secondIdentity);
        container.read(activeUser.notifier).state = secondUserId;
        container.read(activeGuard.notifier).state = SyncIdentityGuard(
          identity: secondIdentity,
          currentSupabaseUserId: () => secondUserId,
        );
        container.invalidate(localDataPartitionControllerProvider);
        await _eventually(
          () =>
              container.read(hermesManagementAccessProvider) ==
              HermesManagementAccess.ready,
        );

        final successor = container.read(hermesMessengerRepositoryProvider);
        await successor.applyTopologySnapshot(
          const HermesTopologySnapshot(
            localDeviceId: '22222222-2222-4222-8222-222222222222',
            gateways: [
              HermesTopologyGateway(
                gatewayId: 'successor-gateway',
                channels: [
                  HermesTopologyChannel(
                    channelId: 'successor-channel',
                    displayName: 'Successor helper',
                    archived: false,
                  ),
                ],
              ),
            ],
          ),
        );
        final successorChannel = await secondDatabase
            .select(secondDatabase.hermesChannelBindings)
            .getSingle();
        final successorMessage = await successor.queueText(
          conversationId: successorChannel.conversationId,
          text: 'successor local work stays open',
        );

        relay.releaseEnrollment();
        await expectLater(
          oldAuth,
          throwsA(
            isA<HermesRelayTransportException>().having(
              (error) => error.statusCode,
              'statusCode',
              403,
            ),
          ),
        );
        oldOperation.close();
        oldOperation = null;

        expect(
          container.read(hermesManagementAccessProvider),
          HermesManagementAccess.ready,
        );
        expect(
          await firstDatabase.select(firstDatabase.messages).get(),
          isEmpty,
        );
        expect(
          await firstDatabase.select(firstDatabase.hermesOutboxItems).get(),
          isEmpty,
        );
        expect(
          (await secondDatabase.select(secondDatabase.messages).get())
              .singleWhere(
                (message) => message.id == successorMessage.localMessageId,
              )
              .content,
          'successor local work stays open',
        );
        expect(
          await secondDatabase.select(secondDatabase.hermesOutboxItems).get(),
          hasLength(1),
        );
      } finally {
        relay.releaseEnrollment();
        oldOperation?.close();
        container.dispose();
        await firstDatabase.close();
        await secondDatabase.close();
      }
    },
  );

  test('late old messenger terminal cannot fence successor delivery', () async {
    const firstUserId = 'account-one';
    const secondUserId = 'account-two';
    final firstIdentity = LocalDataIdentity.authenticated(firstUserId);
    final secondIdentity = LocalDataIdentity.authenticated(secondUserId);
    var currentUserId = firstUserId;
    final firstDatabase = createTestDatabase();
    final secondDatabase = createTestDatabase();
    final oldRelay = _ProviderAccountTerminalRelay();
    final successorRelay = _OwnershipRelay();
    final activeUser = StateProvider<String>((ref) => firstUserId);
    final activeDatabase = StateProvider<AppDatabase>((ref) => firstDatabase);
    final activeRelay = StateProvider<HermesRelayTransport>((ref) => oldRelay);
    final activeGuard = StateProvider<SyncIdentityGuard>(
      (ref) => SyncIdentityGuard(
        identity: firstIdentity,
        currentSupabaseUserId: () => currentUserId,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWith((ref) => ref.watch(activeDatabase)),
        supabaseReadyProvider.overrideWithValue(true),
        hermesBindingMigrationRegistryProvider.overrideWithValue(null),
        currentUserProvider.overrideWith((ref) => _user(ref.watch(activeUser))),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://relay.example.test'),
        ),
        hermesRelayClientProvider.overrideWith((ref) => ref.watch(activeRelay)),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        syncIdentityGuardProvider.overrideWith((ref) => ref.watch(activeGuard)),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(firstIdentity);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    try {
      final oldSession = await container.read(
        hermesRelaySessionProvider.future,
      );
      expect(oldSession, isNotNull);
      final firstRepository = container.read(hermesMessengerRepositoryProvider);
      final firstChannel =
          (await firstDatabase
                  .select(firstDatabase.hermesChannelBindings)
                  .get())
              .singleWhere((channel) => channel.channelId == 'channel-2');
      await firstRepository.queueText(
        conversationId: firstChannel.conversationId,
        text: 'late old terminal',
      );
      await oldRelay.terminalSubmitStarted.future;

      currentUserId = secondUserId;
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(secondIdentity);
      container.read(activeDatabase.notifier).state = secondDatabase;
      container.read(activeRelay.notifier).state = successorRelay;
      container.read(activeGuard.notifier).state = SyncIdentityGuard(
        identity: secondIdentity,
        currentSupabaseUserId: () => currentUserId,
      );
      container.read(activeUser.notifier).state = secondUserId;
      container.invalidate(localDataPartitionControllerProvider);

      final successorSession = await container.read(
        hermesRelaySessionProvider.future,
      );
      expect(successorSession, isNotNull);
      final successorRepository = container.read(
        hermesMessengerRepositoryProvider,
      );
      final successorChannel = await secondDatabase
          .select(secondDatabase.hermesChannelBindings)
          .getSingle();
      final successorMessage = await successorRepository.queueText(
        conversationId: successorChannel.conversationId,
        text: 'successor stays live',
      );
      await successorRelay.firstSubmitEntered.future;
      successorRelay.releaseFirstSubmit();
      await successorSession!.waitForIdle();
      final successorMessageCountBeforeOldReply =
          (await secondDatabase.select(secondDatabase.messages).get()).length;
      final successorGatewayCountBeforeOldReply =
          (await secondDatabase
                  .select(secondDatabase.hermesGatewayAccounts)
                  .get())
              .length;

      oldRelay.releaseTerminalSubmit();
      await oldSession!.waitForIdle();
      await oldSession.dispose(cause: HermesSocketRetireCause.lifecycle);

      expect(
        (await secondDatabase.select(secondDatabase.messages).get())
            .singleWhere(
              (message) => message.id == successorMessage.localMessageId,
            )
            .status,
        MessageStatus.sent,
      );
      expect(
        container.read(hermesManagementAccessProvider),
        HermesManagementAccess.ready,
      );
      expect(
        (await secondDatabase.select(secondDatabase.messages).get()).length,
        successorMessageCountBeforeOldReply,
      );
      expect(
        (await secondDatabase
                .select(secondDatabase.hermesGatewayAccounts)
                .get())
            .length,
        successorGatewayCountBeforeOldReply,
      );
      expect(
        (await firstDatabase
                .select(firstDatabase.hermesOutboxItems)
                .getSingle())
            .state,
        HermesOutboxState.attempting,
      );
    } finally {
      oldRelay.releaseTerminalSubmit();
      oldRelay.releaseAcceptedSubmit();
      successorRelay.releaseFirstSubmit();
      subscription.close();
      container.dispose();
      await firstDatabase.close();
      await secondDatabase.close();
    }
  });

  for (final (status, loseOwnership, laterStatus) in [
    (null, false, null),
    (404, false, null),
    (404, false, 500),
    (500, false, null),
    (401, false, null),
    (403, false, null),
    (404, true, null),
  ]) {
    test(
      'Management refresh after controller reconstruction handles channel $status ownershipLost=$loseOwnership laterStatus=$laterStatus',
      () async {
        SharedPreferences.setMockInitialValues({});
        const userId = 'account-one';
        final identity = LocalDataIdentity.authenticated(userId);
        var partitionStatus = LocalDataPartitionStatus.ready;
        final db = createTestDatabase();
        final relay = _ManagementRelay();
        final governed = status == 500;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            hermesE2eGatewaysProvider.overrideWith(
              (_) async => {if (governed) 'gateway-one': <String, Object>{}},
            ),
            currentUserProvider.overrideWithValue(_user(userId)),
            hermesRelayClientProvider.overrideWithValue(relay),
            hermesRelayLocalDeviceIdProvider.overrideWithValue(
              const AsyncData('11111111-1111-4111-8111-111111111111'),
            ),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: identity,
                currentSupabaseUserId: () => userId,
                partitionStatus: () => partitionStatus,
              ),
            ),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
            hermesManagementAccessProvider.overrideWithValue(
              HermesManagementAccess.ready,
            ),
            hermesCachedManagementTopologyProvider.overrideWith(
              (_) => Stream.value(
                HermesCachedManagementTopology([
                  for (final id in ['gateway-one', 'gateway-two'])
                    HermesCachedManagementGateway(
                      gatewayId: id,
                      availability: HermesManagementGatewayAvailability.unknown,
                      recoveryBlocked: false,
                      channels: [
                        HermesCachedManagementChannel(
                          gatewayId: id,
                          channelId: 'saved-channel',
                          displayName: 'Saved channel',
                          availability:
                              HermesManagementChannelAvailability.available,
                          localConversationId: 7,
                        ),
                      ],
                    ),
                ]),
              ),
            ),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        var subscription = container.listen(
          hermesManagementControllerProvider,
          (_, _) {},
        );
        try {
          final controller = container.read(
            hermesManagementControllerProvider.notifier,
          );
          await container.read(hermesCachedManagementTopologyProvider.future);
          await container.read(hermesRemovedAgentsProvider.future);
          await container.read(hermesE2eGatewaysProvider.future);
          await container.read(hermesMigrationsProvider.future);
          await container.pump();
          relay.managementGateways = [
            HermesRelayManagementGateway(
              gatewayId: 'gateway-one',
              connected: true,
              createdAt: DateTime.utc(2026),
            ),
            HermesRelayManagementGateway(
              gatewayId: 'gateway-two',
              connected: false,
              createdAt: DateTime.utc(2026),
            ),
          ];
          await controller.refresh();
          expect(
            container.read(hermesManagementControllerProvider).gateways,
            hasLength(2),
          );
          relay.managementGateways = [
            if (status != null) relay.managementGateways.first,
            HermesRelayManagementGateway(
              gatewayId: 'gateway-two',
              connected: true,
              createdAt: DateTime.utc(2026),
            ),
          ];
          if (status != null) {
            relay.channelFailure = HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: status,
              requestStage: HermesRelayRequestStage.channels,
            );
          }
          if (laterStatus != null) {
            relay.laterChannelFailure = HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: laterStatus,
              requestStage: HermesRelayRequestStage.channels,
            );
          }
          subscription.close();
          await container.pump();
          subscription = container.listen(
            hermesManagementControllerProvider,
            (_, _) {},
          );
          final rebuilt = container.read(
            hermesManagementControllerProvider.notifier,
          );
          expect(identical(controller, rebuilt), isFalse);
          await container.read(hermesCachedManagementTopologyProvider.future);
          await container.read(hermesRemovedAgentsProvider.future);
          await container.read(hermesE2eGatewaysProvider.future);
          await container.read(hermesMigrationsProvider.future);
          await container.pump();
          expect(
            container.read(hermesManagementControllerProvider).gateways,
            hasLength(2),
          );
          if (loseOwnership) {
            relay.beforeChannelFailure = () =>
                partitionStatus = LocalDataPartitionStatus.switching;
          }
          final session = container.read(
            hermesRelayObservationProvider.notifier,
          );
          if (status == null) {
            session.markTopologyApplied({'gateway-one'});
            await container.pump();
          }
          final result = await rebuilt.refresh();
          final state = container.read(hermesManagementControllerProvider);
          if (status == null) {
            expect(
              state.gateways.map((row) => (row.gatewayId, row.connected)),
              [('gateway-two', true)],
              reason: 'complete omission supersedes the older session',
            );
            session.markTopologyApplied({'gateway-one'});
            await container.pump();
            expect(
              container
                  .read(hermesManagementControllerProvider)
                  .gateways
                  .map((row) => row.gatewayId),
              ['gateway-two', 'gateway-one'],
              reason: 'a newer session can rediscover the saved agent',
            );
          } else if ((status == 404 || status == 500) && !loseOwnership) {
            expect(state.hasConfirmedEmptyGatewayList, isFalse);
            final expectedIds = laterStatus == null
                ? ['gateway-two']
                : <String>[];
            final unreadableIds = [
              'gateway-one',
              if (laterStatus == 500) 'gateway-two',
            ];
            expect(
              state.gateways.map((row) => (row.gatewayId, row.connected)),
              [
                for (final id in expectedIds) (id, true),
                for (final id in unreadableIds)
                  (id, governed && id == 'gateway-one' ? null : false),
              ],
            );
            for (final id in unreadableIds) {
              final row = state.gateways.singleWhere(
                (row) => row.gatewayId == id,
              );
              expect(row.channels.single.displayName, 'Saved channel');
              expect(row.channels.single.localConversationId, 7);
              expect(rebuilt.containsGateway(id), isTrue);
            }
            expect(
              relay.channelRequests.sublist(relay.channelRequests.length - 2),
              ['gateway-one', 'gateway-two'],
            );
            expect(
              container
                  .read(hermesDiscoveredGatewaysProvider)
                  .map((gateway) => gateway.gatewayId),
              expectedIds,
            );
            expect(
              result.outcome,
              HermesManagementOutcome.appliedRefreshPending,
            );
            expect(
              result.problem,
              HermesManagementProblem.temporarilyUnavailable,
            );
            expect(
              logs.join('\n'),
              status == 404
                  ? contains('reason=gateway_channels_not_found')
                  : contains('reason=gateway_unreadable'),
            );
            expect(
              logs.join('\n'),
              status == 404
                  ? contains('errorCode=provider_api_error')
                  : contains('errorCode=hermes_management_gateway_unreadable'),
            );
            expect(logs.join('\n'), contains('requestStage=channels'));
            expect(
              logs.join('\n'),
              contains('errorRuntimeType=ApplicationError'),
            );
            expect(
              logs.join('\n'),
              isNot(contains('reason=retained_after_refresh_error')),
            );
            if (status == 404) {
              if (laterStatus == null) {
                final session = container.read(
                  hermesRelayObservationProvider.notifier,
                );
                session.markTopologyApplied({'gateway-one'});
                await container.pump();
                final named = relay.managementGateways;
                relay.channelFailure = null;
                relay.managementGateways = [named.last];

                await rebuilt.refresh();
                expect(
                  container
                      .read(hermesManagementControllerProvider)
                      .gateways
                      .map((row) => row.gatewayId),
                  ['gateway-two'],
                  reason: 'complete omission supersedes the older session',
                );

                session.markTopologyApplied({'gateway-one'});
                await container.pump();
                expect(
                  container
                      .read(hermesManagementControllerProvider)
                      .gateways
                      .map((row) => row.gatewayId),
                  ['gateway-two', 'gateway-one'],
                  reason: 'a newer session can rediscover the saved agent',
                );
                relay.managementGateways = named;
              }
              relay.channelFailure = null;
              relay.laterChannelFailure = null;
              await rebuilt.refresh();
              expect(
                container
                    .read(hermesManagementControllerProvider)
                    .gateways
                    .map((row) => row.connected),
                [true, true],
              );
            }
          } else {
            expect(
              result.problem,
              status == 500 && !loseOwnership
                  ? HermesManagementProblem.temporarilyUnavailable
                  : HermesManagementProblem.unauthenticated,
            );
            if (loseOwnership) {
              expect(result.problem, HermesManagementProblem.unauthenticated);
            }
            expect(
              logs.join('\n'),
              isNot(contains('reason=gateway_channels_not_found')),
            );
            expect(
              logs.join('\n'),
              contains('reason=retained_after_refresh_error'),
            );
          }
        } finally {
          subscription.close();
          container.dispose();
          await db.close();
        }
      },
    );
  }

  test('receipt recovery blocks new work but keeps cleanup possible', () async {
    const userId = 'account-one';
    const deviceId = '11111111-1111-4111-8111-111111111111';
    final identity = LocalDataIdentity.authenticated(userId);
    final db = createTestDatabase();
    final relay = _ManagementRelay();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        currentUserProvider.overrideWithValue(_user(userId)),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData(deviceId),
        ),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => userId,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    try {
      final messenger = container.read(hermesMessengerRepositoryProvider);
      final recovery = container.read(hermesRecoveryRepositoryProvider);
      await messenger.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: deviceId,
          gateways: [
            HermesTopologyGateway(gatewayId: 'gateway-one', channels: []),
          ],
        ),
      );
      final adopted = await recovery.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-one',
          registeredRecipientId: deviceId,
          registeredDeviceGeneration: '22222222-2222-4222-8222-222222222222',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: deviceId,
            deviceGeneration: null,
          ),
        ),
      );
      await recovery.blockRecovery(
        adopted.fence,
        state: HermesRecoveryState.missingAckProof,
      );

      final repository = container.read(
        hermesManagementRemoteRepositoryProvider,
      )!;
      final blockedCreate = repository.beginOperation();
      await expectLater(
        blockedCreate.createChannel(
          gatewayId: 'gateway-one',
          displayName: 'Blocked',
        ),
        throwsA(
          isA<HermesManagementRepositoryException>().having(
            (error) => error.failure,
            'failure',
            HermesManagementRepositoryFailure.recoveryBlocked,
          ),
        ),
      );
      blockedCreate.close();

      final cleanup = repository.beginOperation();
      await cleanup.setArchived(
        gatewayId: 'gateway-one',
        channelId: '30000000-0000-4000-8000-000000000001',
        archived: true,
      );
      await cleanup.deleteChannel(
        gatewayId: 'gateway-one',
        channelId: '30000000-0000-4000-8000-000000000001',
      );
      await cleanup.revokeGateway('gateway-one');
      cleanup.close();

      expect(relay.createCalls, 0);
      expect(relay.archiveCalls, 1);
      expect(relay.deleteChannelCalls, 1);
      expect(relay.revokeCalls, 1);
      expect(container.read(hermesManagementAbsentGatewayIdsProvider), {
        'gateway-one',
      });
    } finally {
      container.dispose();
      await db.close();
    }
  });

  test(
    'management fences remote auth rejection but not local token failure',
    () async {
      for (final statusCode in [401, 403]) {
        final fixture = _managementFixture(
          _ManagementRelay(
            enrollmentFailure: HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: statusCode,
            ),
          ),
        );
        try {
          final repository = fixture.container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          final operation = repository.beginOperation();
          await expectLater(
            operation.issueEnrollmentCode(),
            throwsA(
              isA<HermesRelayTransportException>().having(
                (error) => error.statusCode,
                'statusCode',
                statusCode,
              ),
            ),
          );
          operation.close();

          expect(
            repository.beginOperation,
            throwsA(
              isA<HermesManagementRepositoryException>().having(
                (error) => error.failure,
                'failure',
                HermesManagementRepositoryFailure.departureFenced,
              ),
            ),
          );
        } finally {
          fixture.container.dispose();
          await fixture.database.close();
        }
      }

      final fixture = _managementFixture(
        _ManagementRelay(
          enrollmentFailure: const HermesRelayTransportException(
            HermesRelayTransportFailure.unauthenticated,
          ),
        ),
      );
      try {
        final repository = fixture.container.read(
          hermesManagementRemoteRepositoryProvider,
        )!;
        final operation = repository.beginOperation();
        await expectLater(
          operation.issueEnrollmentCode(),
          throwsA(isA<HermesRelayTransportException>()),
        );
        operation.close();

        repository.beginOperation().close();
      } finally {
        fixture.container.dispose();
        await fixture.database.close();
      }
    },
  );

  for (final bearerCase in const [
    (name: 'failed token refresh', refreshes: false, bearer: 'old-bearer'),
    (name: 'missing bearer', refreshes: true, bearer: null),
    (name: 'empty bearer', refreshes: true, bearer: ''),
  ]) {
    test(
      'real ${bearerCase.name} sends no enrollment POST and keeps no code',
      () async {
        final auth = _MutableRelayAuth(
          refreshes: bearerCase.refreshes,
          bearer: bearerCase.bearer,
        );
        final fixture = _realEnrollmentFixture(auth);
        final subscription = fixture.container.listen(
          hermesManagementControllerProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        try {
          final result = await fixture.container
              .read(hermesManagementControllerProvider.notifier)
              .issueEnrollmentCode();

          expect(result.outcome, HermesManagementOutcome.rejected);
          expect(result.problem, HermesManagementProblem.unauthenticated);
          expect(
            fixture.container
                .read(hermesManagementControllerProvider)
                .enrollment
                .status,
            HermesEnrollmentStatus.none,
          );
          expect(fixture.adapter.enrollmentPostCalls, 0);
          expect(fixture.adapter.requests, isEmpty);
        } finally {
          subscription.close();
          fixture.container.dispose();
          fixture.dio.close(force: true);
          await fixture.database.close();
        }
      },
    );
  }

  test(
    'real pre-POST bearer failure preserves an active code and timer',
    () async {
      final auth = _MutableRelayAuth(
        refreshes: true,
        bearer: 'fresh-test-bearer',
      );
      final timer = _ProviderManualTimer();
      final fixture = _realEnrollmentFixture(auth, timer: timer);
      final subscription = fixture.container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      try {
        final controller = fixture.container.read(
          hermesManagementControllerProvider.notifier,
        );
        final issued = await controller.issueEnrollmentCode();
        final before = fixture.container
            .read(hermesManagementControllerProvider)
            .enrollment;
        final requestCount = fixture.adapter.requests.length;
        final originalDuration = timer.duration;

        auth.refreshes = false;
        final rejected = await controller.issueEnrollmentCode();
        final after = fixture.container
            .read(hermesManagementControllerProvider)
            .enrollment;

        expect(issued.outcome, HermesManagementOutcome.appliedRefreshPending);
        expect(rejected.outcome, HermesManagementOutcome.rejected);
        expect(after.status, HermesEnrollmentStatus.active);
        expect(after.code, before.code);
        expect(after.expiresAt, before.expiresAt);
        expect(timer.duration, originalDuration);
        expect(timer.isActive, isTrue);
        expect(fixture.adapter.enrollmentPostCalls, 1);
        expect(fixture.adapter.requests.length, requestCount);
      } finally {
        subscription.close();
        fixture.container.dispose();
        fixture.dio.close(force: true);
        await fixture.database.close();
      }
    },
  );
}

({
  StateProvider<User?> selectedUser,
  void Function(LocalDataPartitionStatus) setPartitionStatus,
  StateProvider<AppDatabase> selectedDatabase,
  StateProvider<HermesRelayClient> selectedClient,
  ProviderContainer container,
  AppDatabase database,
  Dio dio,
  _HeldManagementSuccessAdapter adapter,
  void Function() loseOwnership,
})
_heldManagementFixture({
  String channelGatewayId = 'gateway-one',
  bool sessionPending = false,
  String? secondGateway,
  String? fault,
  bool holdChannels = false,
}) {
  const userId = 'account-one';
  final identity = LocalDataIdentity.authenticated(userId);
  var partitionStatus = LocalDataPartitionStatus.ready;
  final database = createTestDatabase();
  final adapter = _HeldManagementSuccessAdapter(
    channelGatewayId: channelGatewayId,
    secondGateway: secondGateway,
    firstGateway: fault == null ? 'gateway-one' : 'gw-one',
    fault: fault,
    holdChannels: holdChannels,
  );
  final dio = Dio()..httpClientAdapter = adapter;
  final guard = SyncIdentityGuard(
    identity: identity,
    currentSupabaseUserId: () => userId,
    partitionStatus: () => partitionStatus,
  );
  if (fault == 'local_pin') {
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.${identity.namespace}.e2e_gateways_v1': jsonEncode({
        'gw-encrypted': {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
          'legacySource': 'gw-one',
        },
      }),
    });
  }
  final relay = HermesRelayClient(
    baseUri: Uri.parse('https://relay.example.test'),
    dio: dio,
    auth: _GuardBackedRelayAuth(guard),
    requireLegacy: HermesE2eGatewayStore(
      identity: identity,
      requireCurrent: () {},
    ).requireLegacy,
    socketConnector: _TerminalSocketConnector(),
  );
  final selectedUser = StateProvider<User?>((ref) => _user(userId));
  final selectedDatabase = StateProvider<AppDatabase>((ref) => database);
  final selectedClient = StateProvider<HermesRelayClient>((ref) => relay);
  final container = ProviderContainer(
    overrides: [
      modelsProvider.overrideWithValue([]),
      if (sessionPending) ...[
        hermesRelaySessionProvider.overrideWith(
          (_) => Completer<HermesRelaySession?>().future,
        ),
        e2eUsableGatewayIdsProvider.overrideWithValue({}),
      ],
      databaseProvider.overrideWith((ref) => ref.watch(selectedDatabase)),
      supabaseReadyProvider.overrideWithValue(true),
      hermesBindingMigrationRegistryProvider.overrideWithValue(null),
      currentUserProvider.overrideWith((ref) => ref.watch(selectedUser)),
      hermesRelayBaseUriProvider.overrideWithValue(
        Uri.parse('https://relay.example.test'),
      ),
      hermesRelayClientProvider.overrideWith(
        (ref) => ref.watch(selectedClient),
      ),
      hermesRelayLocalDeviceIdProvider.overrideWithValue(
        const AsyncData('11111111-1111-4111-8111-111111111111'),
      ),
      syncIdentityGuardProvider.overrideWithValue(guard),
      networkStatusProvider.overrideWithValue(NetworkStatus.online),
      hermesManagementAccessProvider.overrideWithValue(
        HermesManagementAccess.ready,
      ),
    ],
  );
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  return (
    selectedUser: selectedUser,
    setPartitionStatus: (status) => partitionStatus = status,
    selectedDatabase: selectedDatabase,
    selectedClient: selectedClient,
    container: container,
    database: database,
    dio: dio,
    adapter: adapter,
    loseOwnership: () {
      partitionStatus = LocalDataPartitionStatus.switching;
    },
  );
}

({
  ProviderContainer container,
  AppDatabase database,
  Dio dio,
  _CountingEnrollmentAdapter adapter,
})
_realEnrollmentFixture(_MutableRelayAuth auth, {_ProviderManualTimer? timer}) {
  const userId = 'account-one';
  final identity = LocalDataIdentity.authenticated(userId);
  final database = createTestDatabase();
  final adapter = _CountingEnrollmentAdapter();
  final dio = Dio()..httpClientAdapter = adapter;
  final relay = HermesRelayClient(
    baseUri: Uri.parse('https://relay.example.test'),
    dio: dio,
    auth: auth,
    socketConnector: _TerminalSocketConnector(),
  );
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(database),
      currentUserProvider.overrideWithValue(_user(userId)),
      hermesRelayClientProvider.overrideWithValue(relay),
      hermesRelayLocalDeviceIdProvider.overrideWithValue(
        const AsyncData('11111111-1111-4111-8111-111111111111'),
      ),
      syncIdentityGuardProvider.overrideWithValue(
        SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
      ),
      networkStatusProvider.overrideWithValue(NetworkStatus.online),
      hermesManagementAccessProvider.overrideWithValue(
        HermesManagementAccess.ready,
      ),
      hermesManagementNowProvider.overrideWithValue(
        () => DateTime.utc(2026, 9, 7, 12),
      ),
      if (timer != null)
        hermesManagementTimerFactoryProvider.overrideWithValue((
          duration,
          callback,
        ) {
          timer.duration = duration;
          timer.callback = callback;
          return timer;
        }),
    ],
  );
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  return (container: container, database: database, dio: dio, adapter: adapter);
}

({ProviderContainer container, AppDatabase database}) _managementFixture(
  _ManagementRelay relay,
) {
  const userId = 'account-one';
  final identity = LocalDataIdentity.authenticated(userId);
  final database = createTestDatabase();
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(database),
      currentUserProvider.overrideWithValue(_user(userId)),
      hermesRelayClientProvider.overrideWithValue(relay),
      hermesRelayLocalDeviceIdProvider.overrideWithValue(
        const AsyncData('11111111-1111-4111-8111-111111111111'),
      ),
      syncIdentityGuardProvider.overrideWithValue(
        SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
      ),
      networkStatusProvider.overrideWithValue(NetworkStatus.online),
    ],
  );
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  return (container: container, database: database);
}

final class _RelaySessionObserver extends ProviderObserver {
  int disposals = 0;

  @override
  void didDisposeProvider(ProviderObserverContext context) {
    if (context.provider == hermesRelaySessionProvider) disposals++;
  }
}

ProviderContainer _ownershipContainer({
  required String userId,
  required LocalDataIdentity identity,
  required SyncIdentityGuard guard,
  required HermesMessengerRepository repository,
  required _OwnershipRelay relay,
  required NetworkStatus Function() networkStatus,
  Future<String?> Function(Ref ref)? localDeviceId,
}) {
  final container = ProviderContainer(
    overrides: [
      currentUserProvider.overrideWithValue(_user(userId)),
      hermesRelayClientProvider.overrideWithValue(relay),
      hermesRelayLocalDeviceIdProvider.overrideWith(
        localDeviceId ?? (_) async => '11111111-1111-4111-8111-111111111111',
      ),
      hermesMessengerRepositoryProvider.overrideWithValue(repository),
      syncIdentityGuardProvider.overrideWithValue(guard),
      networkStatusProvider.overrideWith((ref) => networkStatus()),
    ],
  );
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  return container;
}

Future<void> _eventually(bool Function() predicate) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(predicate(), isTrue);
}

/// Swaps in a same-account client on [dio] and rebuilds the repository.
Future<void> _replaceRelayClient(
  ProviderContainer container,
  StateProvider<HermesRelayClient> selectedClient,
  Dio dio,
) async {
  container.read(selectedClient.notifier).state = HermesRelayClient(
    baseUri: Uri.parse('https://relay.example.test'),
    dio: dio,
    auth: _AlwaysFreshRelayAuth(),
    socketConnector: _TerminalSocketConnector(),
  );
  await container.pump();
  container.read(hermesManagementRemoteRepositoryProvider);
}

/// Answers held enrollments, or the gateway list, like the authority matrix.
void _answerAuthority(
  _HeldManagementSuccessAdapter adapter,
  String answer, {
  bool gatewayList = false,
}) {
  final terminal = answer.startsWith('account_');
  final status = terminal ? 409 : int.parse(answer);
  final error = terminal ? answer : 'unauthorized';
  if (gatewayList) {
    adapter
      ..gatewayListStatus = status
      ..gatewayListError = error;
  } else {
    adapter
      ..enrollmentStatus = status
      ..enrollmentError = error;
  }
}

/// Releases [adapter] and waits until every held response is rejected.
Future<void> _rejectHeld(
  _HeldManagementSuccessAdapter adapter,
  List<Future<Object?>> responses,
) async {
  final rejected = [
    for (final response in responses)
      expectLater(response, throwsA(isA<HermesRelayTransportException>())),
  ];
  adapter.releaseResponse();
  await Future.wait(rejected);
}

Iterable<String> _linesWith(List<String> logs, List<String> parts) =>
    logs.where((line) => parts.every(line.contains));

final class _InstallStore implements InstallationIdentityStore {
  _InstallStore(this.value);

  String? value;

  @override
  Future<String?> read(String key) async => value;

  @override
  Future<bool> write(String key, String value) async {
    this.value = value;
    return true;
  }
}

User _user(String id) => User(
  id: id,
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: DateTime.utc(2026, 9, 2).toIso8601String(),
);

final class _StartupRelay implements HermesRelayTransport {
  _StartupRelay({
    this.failure,
    List<Object>? failures,
    this.failFirstNetwork = true,
    this.gateways = const [],
    this.firstListStarted,
    this.firstListRelease,
    this.deletePushErrorGatewayId,
  }) : failures = failures ?? <Object>[];

  final Object? failure;
  final List<Object> failures;
  final bool failFirstNetwork;
  final List<HermesRelayGateway> gateways;
  final Completer<void>? firstListStarted;
  final Completer<void>? firstListRelease;
  final String? deletePushErrorGatewayId;
  int listGatewayCalls = 0;
  final List<({String gatewayId, String deviceId})> deletedPushTokens = [];
  final List<({String gatewayId, String deviceId, HermesPushToken token})>
  putPushTokens = [];

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    listGatewayCalls++;
    if (listGatewayCalls == 1 && firstListStarted != null) {
      firstListStarted!.complete();
      await firstListRelease!.future;
    }
    if (failures.isNotEmpty) throw failures.removeAt(0);
    final configuredFailure = failure;
    if (configuredFailure != null) throw configuredFailure;
    if (failFirstNetwork && listGatewayCalls == 1) {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
    }
    return gateways;
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) => throw UnimplementedError();

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {
    deletedPushTokens.add((gatewayId: gatewayId, deviceId: deviceId));
    if (gatewayId == deletePushErrorGatewayId) {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
    }
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) =>
      throw UnimplementedError();

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) => throw UnimplementedError();

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) => throw UnimplementedError();

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    putPushTokens.add((gatewayId: gatewayId, deviceId: deviceId, token: token));
  }

  @override
  Future<HermesRelayDevice> registerDevice(String gatewayId, String deviceId) =>
      throw UnimplementedError();

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) => throw UnimplementedError();
}

final class _StaticPushTokenSource implements HermesPushTokenSource {
  @override
  Future<HermesPushToken?> currentToken() async =>
      const HermesPushToken(HermesPushProvider.fcm, 'private-test-token');

  @override
  Stream<HermesPushToken?> get tokenChanges => const Stream.empty();
}

const _fixtureEnrollmentCode = 'successor-code';

String? _matrixReason(String? caseId, String effect) =>
    caseId == null ? null : 'B1-PRODUCT $caseId $effect';

final class _MatrixRelayFixture {
  _MatrixRelayFixture(
    this.container,
    this.relay,
    this.preview,
    this.logs,
    this.httpProbe,
  );

  static final _relayAvailable = StateProvider<bool>((_) => true);
  static const account = 'matrix-synthetic-owner';
  static const validId = '11111111-1111-4111-8111-111111111111';
  final ProviderContainer container;
  final _MatrixRelay relay;
  final _MatrixPreviewProbe preview;
  final SilentErrorLogCapture logs;
  final _MatrixRelayRecordingAdapter? httpProbe;
  int sdkLogoutCalls = 0;
  final failure = StateError('matrix synthetic installation failure');
  final tokens = _ControllablePushTokenSource();
  String? _deviceId = validId;
  int _restarts = 0;
  int _sessionBuilds = 0;

  AuthDepartureCoordinator get coordinator =>
      container.read(authDepartureCoordinatorProvider);

  ({int restarts, int sessionBuilds, int reconciliations, int nativeCalls})
  get spontaneousWork => (
    restarts: _restarts,
    sessionBuilds: _sessionBuilds,
    reconciliations: preview.markerReads,
    nativeCalls: preview.nativeCalls,
  );

  List<String> get releaseEvents => logs.lines
      .where((line) => line.contains('stage=local_departure_release'))
      .toList();

  static Future<_MatrixRelayFixture> startConcrete() async {
    SharedPreferences.setMockInitialValues({});
    var logoutCalls = 0;
    _MatrixRelayFixture? fixture;
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
      httpClient: MockClient((request) async {
        if (request.url.path == '/auth/v1/logout') {
          logoutCalls++;
          fixture?.sdkLogoutCalls = logoutCalls;
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(() => Supabase.instance.dispose());
    final sdk = Supabase.instance.client;
    DeviceSessionAvailability.forClient(sdk).unavailable = true;
    final auth = sdk.auth;
    await auth.setInitialSession(
      jsonEncode(
        Session(
          accessToken: 'synthetic-access',
          refreshToken: 'synthetic-refresh',
          tokenType: 'bearer',
          user: _user(account),
        ).toJson(),
      ),
    );
    final adapter = _MatrixRelayRecordingAdapter();
    final started = await start(httpProbe: adapter, sdkAuth: auth);
    fixture = started;
    started.sdkLogoutCalls = logoutCalls;
    final session = await started.container.read(
      hermesRelaySessionProvider.future,
    );
    expect(session, isNotNull);
    await session!.waitForIdle();
    await started.preview.initialCommit.future.timeout(
      const Duration(seconds: 10),
    );
    await started.container
        .read(hermesPreviewRegistrationProvider)!
        .waitForIdle();
    await started.container.pump();
    await started.expectSavedChoice();
    expect(started.preview.admissions, (1, 1));
    expect(started.preview.receiptLifetimes, started.preview.requestLifetimes);
    expect(started.preview.closedLifetimes, isEmpty);
    expect(
      started.container.read(hermesAdmittedPreviewOwnerProvider),
      isNotNull,
    );
    expect(
      started.container.read(hermesManagementAccessProvider),
      HermesManagementAccess.ready,
    );
    expect(adapter.pushWrites, hasLength(1));
    expect(adapter.persistedPushToken, _MatrixPreviewProbe.fid);
    await started.probeManagement(allowed: true);
    return started;
  }

  static Future<_MatrixRelayFixture> start({
    bool withBridge = true,
    _MatrixRelayRecordingAdapter? httpProbe,
    GoTrueClient? sdkAuth,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final database = createTestDatabase();
    addTearDown(database.close);
    final identity = LocalDataIdentity.authenticated(account);
    final backend = FakeSyncServer.entitled().newClient(userId: account);
    final relay = _MatrixRelay();
    final uri = Uri.parse('https://relay.example.test');
    final HermesRelayTransport relayTransport;
    if (httpProbe == null) {
      relayTransport = relay;
    } else {
      final dio = Dio()..httpClientAdapter = httpProbe;
      addTearDown(() => dio.close(force: true));
      relayTransport = HermesRelayClient(
        baseUri: uri,
        dio: dio,
        auth: _AlwaysFreshRelayAuth(),
        socketConnector: _TerminalSocketConnector(),
      );
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      addTearDown(binding.resetInternalState);
    }
    final root = await Directory.systemTemp.createTemp('departure-matrix-');
    addTearDown(() => root.delete(recursive: true));
    final preview = _MatrixPreviewProbe(
      File('${root.path}/hermes_preview_veto'),
    );
    if (httpProbe == null) {
      await preview.marker.writeAsString('enablePending\nnone\n');
    }
    final veto = HermesPreviewVeto(
      resolveRoot: () async {
        preview.markerReads++;
        return root.path;
      },
      replace: (_, contents) async {
        preview.markerWrites++;
        await preview.marker.writeAsString(contents);
        if (contents == 'enablePending\nnone\n') {
          preview.pendingMarker?.complete();
        }
        if (contents == 'on\nnone\n') {
          preview.markerCommitted = true;
          if (!preview.initialCommit.isCompleted) {
            preview.initialCommit.complete();
          }
        }
      },
    );
    addTearDown(
      () => veto.reconcile(
        savedOn: false,
        isCurrent: () => false,
        admit: (_, _, _) => fail('Teardown cannot admit a preview owner'),
      ),
    );
    final bridge = withBridge ? preview.connect() : null;
    if (bridge != null) {
      addTearDown(bridge.dispose);
      await bridge.outcomeDrain;
    }
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    late _MatrixRelayFixture fixture;
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        currentUserProvider.overrideWithValue(_user(account)),
        supabaseReadyProvider.overrideWithValue(true),
        hermesRelayBaseUriProvider.overrideWithValue(uri),
        supabaseClientProvider.overrideWithValue(
          sdkAuth == null
              ? FakeSupabaseAdapter(backend)
              : AuthOverrideSupabaseAdapter(backend, (_) => sdkAuth),
        ),
        hermesRelayClientProvider.overrideWith(
          (ref) => ref.watch(_relayAvailable) ? relayTransport : null,
        ),
        hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
        hermesPreviewVetoProvider.overrideWithValue(veto),
        hermesRelayLocalDeviceIdProvider.overrideWith((_) async {
          return fixture._deviceId ?? (throw fixture.failure);
        }),
        hermesE2eGatewaysProvider.overrideWith((_) async => {}),
        hermesPushTokenSourceProvider.overrideWith(
          (_) => httpProbe == null ? fixture.tokens : fixture.fidSource,
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(
          DriftHermesMessengerRepository(database),
        ),
        hermesRelaySessionRestartProvider.overrideWithValue((
          _, {
          refresh = false,
        }) {
          fixture._restarts++;
        }),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => account,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    fixture = _MatrixRelayFixture(container, relay, preview, logs, httpProbe);
    addTearDown(fixture.tokens.close);
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    if (httpProbe != null) {
      await container
          .read(notificationContentVisibilityProvider.notifier)
          .setVisibility(NotificationContentVisibility.showContent);
    }
    container.listen(hermesRelaySessionProvider, (previous, next) {
      if (next.isLoading) fixture._sessionBuilds++;
    }, fireImmediately: true);
    return fixture;
  }

  Future<void> control(String caseId) async {
    final session = await container.read(hermesRelaySessionProvider.future);
    expect(session, isNotNull);
    await session!.waitForIdle();
    expect(relay.observedPushTokens, hasLength(1));
    await probeRelayRebuild(allowed: true);
    await probeManagement(allowed: true);
    if (container.read(hermesAndroidFcmBridgeProvider) != null) {
      await _eventually(() => preview.markerCommitted);
      await probePreview(enabled: true);
    } else {
      expect(container.read(hermesPreviewRegistrationProvider), isNull);
      expect(preview.nativeCalls, 0);
    }
    debugPrint('B1-CONTROL $caseId');
  }

  Future<void> setRelayAvailable(bool available) async {
    container.read(_relayAvailable.notifier).state = available;
    await container.pump();
  }

  Future<HermesRelaySession?> rebuild({required String? deviceId}) {
    if (_deviceId != deviceId) {
      _deviceId = deviceId;
      container.invalidate(hermesRelayLocalDeviceIdProvider);
    }
    container.invalidate(hermesRelaySessionProvider);
    return container.read(hermesRelaySessionProvider.future);
  }

  Future<Future<void> Function()> holdManagementRejection({
    required bool terminal,
  }) async {
    final error = terminal
        ? const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.accountDeleting,
          )
        : const HermesRelayTransportException(
            HermesRelayTransportFailure.unauthenticated,
            statusCode: 401,
          );
    final entered = Completer<void>();
    final unblock = Completer<void>();
    relay.heldEnrollment = (entered: entered, unblock: unblock.future);
    relay.enrollmentError = error;
    final operation = container
        .read(hermesManagementRemoteRepositoryProvider)!
        .beginOperation();
    final rejected = expectLater(
      operation.issueEnrollmentCode(),
      throwsA(same(error)),
    );
    addTearDown(() async {
      if (!unblock.isCompleted) unblock.complete();
      operation.close();
      await rejected;
    });
    await entered.future.timeout(const Duration(seconds: 10));
    return () async {
      unblock.complete();
      await rejected;
      operation.close();
    };
  }

  Future<void> closePreview() async {
    final registration = container.read(hermesPreviewRegistrationProvider);
    await registration?.depart(account).closed;
  }

  Future<void> failPreparation(AuthDepartureLease lease) async {
    await closePreview();
    await expectLater(coordinator.prepare(lease), throwsA(same(failure)));
  }

  Object get validDepartureBinding {
    // Read the private provider's actual value from the active graph.
    final provider = container
        .allProviders()
        .singleWhere(
          (entry) =>
              entry.provider.runtimeType.toString() ==
              'FutureProvider<_HermesRelayDepartureBinding?>',
        )
        .provider;
    final state = container.read(provider) as AsyncData<Object?>;
    return state.value!;
  }

  Future<void> failRetainedPreparation(AuthDepartureLease lease) async {
    await closePreview();
    await failDrain(() => coordinator.prepare(lease));
  }

  Future<void> failGrouped(
    AuthDepartureLease lease, {
    bool firstDrain = false,
  }) {
    final service = container.read(syncAuthProvider);
    return failDrain(
      () => service.prepareForAuthDeparture(lease),
      firstDrain: firstDrain,
    );
  }

  Future<void> failDrain(
    Future<void> Function() prepare, {
    bool firstDrain = false,
    void Function()? beforeThrow,
  }) async {
    final caller = firstDrain
        ? r'_HermesRelayDepartureBinding._prepare'
        : r'HermesPushRegistrationDeparture._prepare';
    final join = RegExp(
      r'Future.wait[^\n]*\n'
      r'[^\n]*_HermesRelayDepartureBinding._stopAndDrainLiveSessions[^\n]*\n'
      '[^\n]*${RegExp.escape(caller)}',
    );
    var injected = false;
    final work = runZoned(
      prepare,
      zoneSpecification: ZoneSpecification(
        registerUnaryCallback: <R, T>(self, parent, zone, callback) {
          if (!injected && join.hasMatch(StackTrace.current.toString())) {
            injected = true;
            beforeThrow?.call();
            throw failure;
          }
          return parent.registerUnaryCallback(zone, callback);
        },
      ),
    );
    await expectLater(work, throwsA(same(failure)));
    expect(injected, isTrue);
  }

  HermesAndroidFcmPushTokenSource get fidSource =>
      HermesAndroidFcmPushTokenSource(
        container.read(hermesAndroidFcmBridgeProvider)!,
      );

  Future<void> expectSavedChoice() async {
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.getString('notification_content_visibility'),
      'showContent',
    );
    expect(await preview.marker.readAsString(), 'on\nnone\n');
  }

  Future<void> reconcileUnchanged() async {
    final registration = container.read(hermesPreviewRegistrationProvider)!;
    final reads = preview.markerReads;
    final writes = preview.markerWrites;
    final io = _ImmediatePreviewMarkerReads(preview.marker);
    // The provider reconciler is fire-and-forget. Give marker reads immediate
    // futures so one event turn drains its microtask chain even on refusal.
    await IOOverrides.runWithIOOverrides(() async {
      registration.reconcile!.call();
      await Future<void>(() {});
      await container.pump();
    }, io);
    expect(io.reads, greaterThanOrEqualTo(1));
    expect(preview.markerReads, greaterThan(reads));
    expect(preview.markerWrites, writes);
  }

  void expectGroupRetired() {
    final bridge = container.read(hermesAndroidFcmBridgeProvider)!;
    expect(bridge.previewAccountRetired(account), isTrue);
    expect(preview.closedLifetimes, [preview.requestLifetimes.single]);
  }

  Future<void> probeRetiredPreview() async {
    final before = preview.admissions;
    final owner = container.read(hermesAdmittedPreviewOwnerProvider);
    await reconcileUnchanged();
    expect(preview.enabledRequests - before.$1, 0);
    expect(preview.enabledReceipts - before.$2, 0);
    expect(container.read(hermesAdmittedPreviewOwnerProvider), same(owner));
  }

  Future<void> expectFreshReceipt(String original, (int, int) before) async {
    final lifetime = preview.requestLifetimes.skip(before.$1).single;
    expect(lifetime, isNot(original));
    expect(preview.receiptLifetimes.skip(before.$2), [lifetime]);
    final bridge = container.read(hermesAndroidFcmBridgeProvider)!;
    final owner = container.read(hermesAdmittedPreviewOwnerProvider);
    expect(owner, isNotNull);
    // A stale or unconsumed owner cannot reach the platform on this method.
    final contexts = preview.consumedLifetimes.length;
    await bridge.setE2ePreviewContext(
      owner: owner!,
      gateways: const [],
      enabled: true,
    );
    expect(preview.consumedLifetimes.skip(contexts), [lifetime]);
  }

  Future<Future<void> Function()> holdConcreteManagementRejection({
    required bool terminal,
  }) async {
    final adapter = httpProbe!;
    final status = terminal ? 409 : 401;
    final before = adapter.managementPosts;
    adapter.rejectionStatus = status;
    final operation = container
        .read(hermesManagementRemoteRepositoryProvider)!
        .beginOperation();
    final rejected = expectLater(
      operation.issueEnrollmentCode(),
      throwsA(
        isA<HermesRelayTransportException>().having(
          (error) => error.statusCode,
          'status',
          status,
        ),
      ),
    );
    Future<void> finish() async {
      if (!adapter.releaseRejection.isCompleted) {
        adapter.releaseRejection.complete();
      }
      try {
        await rejected;
      } finally {
        operation.close();
      }
    }

    addTearDown(finish);
    await adapter.rejectionEntered.future.timeout(const Duration(seconds: 10));
    expect(adapter.managementPosts - before, 1);
    return finish;
  }

  Future<HermesRelaySession?> settleSessionRebuild() async {
    container.invalidate(hermesRelaySessionProvider);
    final session = await container.read(hermesRelaySessionProvider.future);
    await session?.waitForIdle();
    await container.pump();
    return session;
  }

  void expectFlat(
    Object before,
    String caseId,
    String action, {
    Object? observed,
  }) {
    expect(
      observed ?? spontaneousWork,
      before,
      reason: _matrixReason(
        caseId,
        '$action starts no session, restart or preview work',
      ),
    );
  }

  Future<void> probeManagement({
    required bool allowed,
    String? caseId,
    HermesManagementRemoteRepository? repository,
    HermesManagementRepositoryFailure rejection =
        HermesManagementRepositoryFailure.departureFenced,
  }) async {
    int dispatches() => httpProbe?.managementPosts ?? relay.enrollments;
    final before = dispatches();
    final remote =
        repository ?? container.read(hermesManagementRemoteRepositoryProvider)!;
    if (allowed) {
      final operation = remote.beginOperation();
      try {
        expect(
          (await operation.issueEnrollmentCode()).code,
          _fixtureEnrollmentCode,
          reason: _matrixReason(
            caseId,
            'management returns the synthetic enrollment',
          ),
        );
      } finally {
        operation.close();
      }
    } else {
      expect(
        remote.beginOperation,
        throwsA(
          isA<HermesManagementRepositoryException>().having(
            (error) => error.failure,
            'failure',
            rejection,
          ),
        ),
        reason: _matrixReason(
          caseId,
          'management admission rejects with ${rejection.name}',
        ),
      );
    }
    expect(
      dispatches() - before,
      allowed ? 1 : 0,
      reason: _matrixReason(
        caseId,
        'management dispatches ${allowed ? 1 : 0} transport calls',
      ),
    );
  }

  Future<void> probeClosed(String caseId) async {
    await probeManagement(allowed: false, caseId: caseId);
    await probeRelayRebuild(allowed: false, caseId: caseId);
    await probePreview(enabled: false, caseId: caseId);
  }

  Future<void> probeRelayRebuild({
    required bool allowed,
    String? caseId,
  }) async {
    int writes() =>
        httpProbe?.pushWrites.length ?? relay.observedPushTokens.length;
    final before = writes();
    final session = await rebuild(deviceId: validId);
    if (allowed) {
      expect(
        session,
        isNotNull,
        reason: _matrixReason(
          caseId,
          'valid-ID rebuild starts a relay session',
        ),
      );
      await session!.waitForIdle();
    } else {
      expect(
        session,
        isNull,
        reason: _matrixReason(
          caseId,
          'valid-ID rebuild admits no relay session',
        ),
      );
    }
    expect(
      writes() - before,
      allowed ? 1 : 0,
      reason: _matrixReason(
        caseId,
        'valid-ID rebuild writes ${allowed ? 1 : 0} push registrations',
      ),
    );
    if (allowed && httpProbe != null) {
      expect(httpProbe!.persistedPushToken, _MatrixPreviewProbe.fid);
    }
  }

  Future<void> probePreview({required bool enabled, String? caseId}) async {
    final registration = container.read(hermesPreviewRegistrationProvider)!;
    final before = (preview.enabledRequests, preview.enabledReceipts);
    final initialOwner = container.read(hermesAdmittedPreviewOwnerProvider);
    final pending = Completer<void>();
    preview.pendingMarker = pending;
    preview.markerCommitted = false;
    // Exercise the ordinary provider reconciliation of a saved enabled choice.
    // Its pending-marker write signals that it reached the admission path.
    await preview.marker.delete();
    registration.reconcile!.call();
    await pending.future.timeout(const Duration(seconds: 10));
    await container.pump();
    expect(
      preview.enabledRequests - before.$1,
      enabled ? 1 : 0,
      reason: _matrixReason(
        caseId,
        'ordinary reconciliation sends ${enabled ? 1 : 0} enabled native requests',
      ),
    );
    expect(
      preview.enabledReceipts - before.$2,
      enabled ? 1 : 0,
      reason: _matrixReason(
        caseId,
        'ordinary reconciliation receives ${enabled ? 1 : 0} enabled native receipts',
      ),
    );
    expect(
      container.read(hermesAdmittedPreviewOwnerProvider),
      same(initialOwner),
      reason: _matrixReason(
        caseId,
        'ordinary reconciliation preserves the owner lifetime',
      ),
    );
    if (enabled) {
      await _eventually(() => preview.markerCommitted);
    }
    preview.pendingMarker = null;
  }

  void expectRelease(String outcome, String reason, {required String caseId}) {
    final events = releaseEvents;
    expect(
      events,
      hasLength(2),
      reason: _matrixReason(
        caseId,
        'local release emits exactly one diagnostic pair',
      ),
    );
    final started = _releaseFields(
      events.first,
      terminal: false,
      failed: false,
    );
    final finished = _releaseFields(
      events.last,
      terminal: true,
      failed: outcome == 'failed',
    );
    expect(
      started['event'],
      'sync.authentication.started',
      reason: _matrixReason(
        caseId,
        'local release starts with the registered started event',
      ),
    );
    expect(
      finished['event'],
      'sync.authentication.$outcome',
      reason: _matrixReason(
        caseId,
        'local release ends with the registered $outcome event',
      ),
    );
    expect(
      finished['reason'],
      reason,
      reason: _matrixReason(caseId, 'local release reports $outcome/$reason'),
    );
    if (outcome == 'failed') {
      expect(
        finished['errorCode'],
        'sync_auth_unexpected_exception',
        reason: _matrixReason(
          caseId,
          'throwing release has the registered unexpected auth error code',
        ),
      );
    }
    final operation = started['operationId'];
    expect(operation, matches(r'^\d+$'));
    expect(finished['operationId'], operation);
    final elapsed = finished['elapsedMs'];
    expect(elapsed, matches(r'^\d+$'));
    expect(int.parse(elapsed!), inInclusiveRange(0, 10000));
    expect(events.join('\n'), isNot(contains(account)));
    expect(events.join('\n'), isNot(contains(validId)));
    expect(events.join('\n'), isNot(contains(failure.message)));
  }
}

Map<String, String> _releaseFields(
  String line, {
  required bool terminal,
  required bool failed,
}) {
  final envelope = RegExp(
    r'^\[[^\]\r\n]+\] +[A-Z]+ +\[[A-Z]+\] ((?:[a-zA-Z][a-zA-Z0-9]*=[^\s=]+ ?)+)$',
  ).firstMatch(line);
  expect(envelope, isNotNull);
  final fields = envelope!.group(1)!.split(' ');
  expect(fields, contains('stage=local_departure_release'));
  expect(
    fields.map((field) => field.split('=').first),
    unorderedEquals([
      'event',
      'stage',
      'operationId',
      if (terminal) ...['reason', 'elapsedMs'],
      if (failed) 'errorCode',
    ]),
  );
  return {
    for (final field in fields) field.split('=').first: field.split('=').last,
  };
}

// The candidate's instance member takes precedence over this parent fallback.
extension ParentPreviewReleasePort on AuthDepartureLease {
  void attributePreviewRelease(bool? Function() release) {}
}

final class _ImmediatePreviewMarkerReads extends IOOverrides {
  _ImmediatePreviewMarkerReads(this.marker);

  final File marker;
  int reads = 0;

  @override
  File createFile(String path) => path == marker.path
      ? _PreviewMarkerRead(marker, () => reads++)
      : super.createFile(path);
}

final class _PreviewMarkerRead extends Fake implements File {
  _PreviewMarkerRead(this.marker, this.onRead);

  final File marker;
  final void Function() onRead;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    onRead();
    return marker.readAsStringSync(encoding: encoding);
  }
}

final class _MatrixRelayRecordingAdapter extends _TerminalRelayAdapter {
  _MatrixRelayRecordingAdapter() : super('account_deleted');

  final pushWrites = <RequestOptions>[];
  final rejectionEntered = Completer<void>();
  final releaseRejection = Completer<void>();
  int? rejectionStatus;
  String? persistedPushToken;

  int get managementPosts => requests
      .where(
        (request) =>
            request.method == 'POST' &&
            request.uri.path.endsWith('/enrollment-tokens'),
      )
      .length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final endpoint = options.uri.pathSegments.last;
    if (endpoint == 'enrollment-tokens' && options.method == 'POST') {
      requests.add(options);
      if (rejectionStatus case final status?) {
        rejectionEntered.complete();
        await releaseRejection.future;
        return _json(status, {
          'error': status == 409 ? 'account_deleted' : 'authorization_rejected',
        });
      }
      return _json(201, {
        'enrollmentToken': _fixtureEnrollmentCode,
        'expiresAt': 2000000000,
      });
    }

    if (endpoint == 'preview-credential' && options.method == 'POST') {
      requests.add(options);
      return _json(200, {
        'credential': 'synthetic-preview',
        'expiresAt': 4000000000000,
      });
    }

    if (endpoint == 'push-token' && options.method == 'PUT') {
      expect(options.uri.pathSegments, [
        'v1',
        'relay',
        'gateways',
        'gateway-one',
        'devices',
        _MatrixRelayFixture.validId,
        'push-token',
      ]);
      expect(options.data, {
        'provider': 'fcm',
        'token': _MatrixPreviewProbe.fid,
      });
      pushWrites.add(options);
      persistedPushToken = (options.data as Map)['token'] as String;
    }
    if (endpoint == 'push-token' && options.method == 'DELETE') {
      persistedPushToken = null;
    }
    return super.fetch(options, requestStream, cancelFuture);
  }

  ResponseBody _json(int status, Map<String, Object> data) =>
      ResponseBody.fromString(
        jsonEncode(data),
        status,
        headers: const {
          'content-type': ['application/json'],
        },
      );
}

final class _MatrixPreviewProbe {
  _MatrixPreviewProbe(this.marker);

  static const fid = 'c012345678901234567890';
  final File marker;
  final initialCommit = Completer<void>();
  final requestLifetimes = <String>[];
  final receiptLifetimes = <String>[];
  final closedLifetimes = <String?>[];
  final consumedLifetimes = <String>[];
  (int, int) get admissions => (enabledRequests, enabledReceipts);
  int markerWrites = 0;
  Completer<void>? pendingMarker;
  bool markerCommitted = false;
  int markerReads = 0;
  int nativeCalls = 0;
  int enabledRequests = 0;
  int enabledReceipts = 0;

  HermesAndroidFcmBridge connect() {
    const methods = MethodChannel('departure_matrix/preview_methods');
    const events = EventChannel('departure_matrix/preview_events');
    const eventControl = MethodChannel('departure_matrix/preview_events');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(methods, _captureMethod);
    messenger.setMockMethodCallHandler(eventControl, (_) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(methods, null);
      messenger.setMockMethodCallHandler(eventControl, null);
    });
    return HermesAndroidFcmBridge(
      platform: const MethodChannelHermesAndroidFcmPlatform(
        methodChannel: methods,
        eventChannel: events,
      ),
    );
  }

  Future<Object?> _captureMethod(MethodCall call) async {
    nativeCalls++;
    final arguments = call.arguments;
    if (call.method == 'currentInstallationId') return fid;
    if (call.method == 'clearPreviewCredential' &&
        arguments is Map &&
        arguments['departure'] == true) {
      closedLifetimes.add(arguments['ownerLifetime'] as String?);
    }
    if (call.method == 'setE2ePreviewContext' &&
        arguments is Map &&
        !arguments.containsKey('terminal') &&
        arguments['ownerLifetime'] is String) {
      consumedLifetimes.add(arguments['ownerLifetime'] as String);
    }
    if (call.method != 'setE2ePreviewContext' ||
        arguments is! Map ||
        !arguments.containsKey('terminal')) {
      return null;
    }
    if (arguments['enabled'] == true) {
      enabledRequests++;
      requestLifetimes.add(arguments['ownerLifetime'] as String);
      await Future<void>.value();
      enabledReceipts++;
      receiptLifetimes.add(arguments['ownerLifetime'] as String);
    }
    return {
      'ownerLifetime': arguments['ownerLifetime'],
      'terminal': arguments['terminal'],
      'enabled': arguments['enabled'],
    };
  }
}

final class _MatrixRelay extends _OwnershipRelay {
  int enrollments = 0;
  ({Completer<void> entered, Future<void> unblock})? heldEnrollment;

  @override
  Future<HermesRelayEnrollmentCode> issueEnrollmentCode() async {
    enrollments++;
    if (heldEnrollment case final hold?) {
      heldEnrollment = null;
      hold.entered.complete();
      await hold.unblock;
    }
    return super.issueEnrollmentCode();
  }
}

class _OwnershipRelay
    implements HermesRelayTransport, HermesRelayManagementTransport {
  _OwnershipRelay({this.channelLabel = 'Helper'});

  final String channelLabel;
  HermesRelayTransportException? gatewayListError;
  Completer<void>? gatewayListEntered;
  Future<void>? gatewayListRelease;
  HermesRelayTransportException? enrollmentError;
  final firstSubmitEntered = Completer<void>();
  final _firstSubmitRelease = Completer<void>();
  int listGatewayCalls = 0;
  int submitCalls = 0;
  final observedPushTokens = <HermesPushToken>[];
  final openedGateways = <String>[];

  void releaseFirstSubmit() {
    if (!_firstSubmitRelease.isCompleted) _firstSubmitRelease.complete();
  }

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    listGatewayCalls++;
    final entered = gatewayListEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    if (gatewayListRelease case final release?) await release;
    if (gatewayListError case final error?) throw error;
    return const [HermesRelayGateway(gatewayId: 'gateway-1', active: true)];
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async => [
    HermesRelayChannel(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
      displayName: channelLabel,
      archived: false,
    ),
  ];

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async => HermesRelayDevice(deviceId: deviceId, createdAt: 1);

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    openedGateways.add(gatewayId);
    return _OwnershipSocket();
  }

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async => HermesRelayEventPage(events: const [], nextCursor: afterCursor);

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {}

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async {
    submitCalls++;
    if (submitCalls == 1) {
      firstSubmitEntered.complete();
      await _firstSubmitRelease.future;
    }
    return HermesRelaySubmission(
      gatewayId: gatewayId,
      channelId: channelId,
      messageId: clientMessageId,
      bufferId: 'buffer-$submitCalls',
      eventId: 'event-$submitCalls',
      sequence: submitCalls,
    );
  }

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    observedPushTokens.add(token);
  }

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {}

  @override
  Future<List<HermesRelayManagementGateway>> listManagementGateways() async =>
      const [];

  @override
  Future<List<HermesRelayManagementChannel>> listManagementChannels(
    String gatewayId,
  ) async => const [];

  @override
  Future<HermesRelayEnrollmentCode> issueEnrollmentCode() async {
    if (enrollmentError case final error?) throw error;
    return HermesRelayEnrollmentCode(
      code: _fixtureEnrollmentCode,
      expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
    );
  }

  @override
  Future<HermesRelayManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) => throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<void> revokeGateway(String gatewayId) => throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) => throw UnimplementedError();
}

final class _OwnershipSocket implements HermesRelayLiveSocket {
  final _frames = StreamController<Object?>();

  @override
  Stream<Object?> get frames => _frames.stream;

  @override
  Future<void> get ready async {}

  @override
  Future<void> close() => _frames.close();
}

final class _ProviderAccountTerminalRelay
    implements HermesRelayTransport, HermesRelayManagementTransport {
  final acceptedSubmitStarted = Completer<void>();
  final terminalSubmitStarted = Completer<void>();
  final _acceptedSubmitRelease = Completer<void>();
  final _terminalSubmitRelease = Completer<void>();
  final List<_ProviderTerminalSocket> sockets = [];
  int networkCalls = 0;

  void releaseAcceptedSubmit() {
    if (!_acceptedSubmitRelease.isCompleted) {
      _acceptedSubmitRelease.complete();
    }
  }

  void releaseTerminalSubmit() {
    if (!_terminalSubmitRelease.isCompleted) {
      _terminalSubmitRelease.complete();
    }
  }

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    networkCalls++;
    return const [
      HermesRelayGateway(gatewayId: 'gateway-1', active: true),
      HermesRelayGateway(gatewayId: 'gateway-2', active: true),
    ];
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async {
    networkCalls++;
    final suffix = gatewayId.endsWith('1') ? '1' : '2';
    return [
      HermesRelayChannel(
        gatewayId: gatewayId,
        channelId: 'channel-$suffix',
        displayName: 'Helper $suffix',
        archived: false,
      ),
    ];
  }

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async {
    networkCalls++;
    return HermesRelayDevice(deviceId: deviceId, createdAt: 1);
  }

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async {
    networkCalls++;
    return HermesRelayEventPage(events: const [], nextCursor: afterCursor);
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {
    networkCalls++;
  }

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    networkCalls++;
    final socket = _ProviderTerminalSocket();
    sockets.add(socket);
    return socket;
  }

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async {
    networkCalls++;
    if (gatewayId == 'gateway-1') {
      if (!acceptedSubmitStarted.isCompleted) acceptedSubmitStarted.complete();
      await _acceptedSubmitRelease.future;
      return HermesRelaySubmission(
        gatewayId: gatewayId,
        channelId: channelId,
        messageId: clientMessageId,
        bufferId: 'accepted-buffer',
        eventId: 'accepted-event',
        sequence: 11,
      );
    }
    if (!terminalSubmitStarted.isCompleted) terminalSubmitStarted.complete();
    await _terminalSubmitRelease.future;
    throw const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 409,
      code: HermesRelayErrorCode.accountDeleting,
    );
  }

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    networkCalls++;
  }

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {
    networkCalls++;
  }

  @override
  Future<List<HermesRelayManagementGateway>> listManagementGateways() async {
    networkCalls++;
    return const [];
  }

  @override
  Future<List<HermesRelayManagementChannel>> listManagementChannels(
    String gatewayId,
  ) async {
    networkCalls++;
    return const [];
  }

  @override
  Future<HermesRelayEnrollmentCode> issueEnrollmentCode() async {
    networkCalls++;
    return HermesRelayEnrollmentCode(
      code: 'not-used',
      expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
    );
  }

  @override
  Future<HermesRelayManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) => throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<void> revokeGateway(String gatewayId) => throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) => throw UnimplementedError();
}

final class _ProviderTerminalSocket implements HermesRelayLiveSocket {
  final _frames = StreamController<Object?>();

  bool get isClosed => _frames.isClosed;

  @override
  Stream<Object?> get frames => _frames.stream;

  @override
  Future<void> get ready async {}

  @override
  Future<void> close() => _frames.close();
}

Future<SecureProtocolStore> _pairedProtocol(
  LocalDataIdentity identity,
  String binding,
) async {
  final state = SecureProtocolStore(
    identity: identity,
    binding: binding,
    requireCurrent: () {},
  );
  final keys = BindingKeys(
    SecureProtocolStore(
      identity: identity,
      binding: binding,
      record: ProtocolRecord.authority,
      requireCurrent: () {},
    ),
  );
  final device = await keys.create(owner: true);
  final connectorKeys = BindingKeys(
    SecureProtocolStore(
      identity: LocalDataIdentity.authenticated('connector'),
      binding: binding,
      record: ProtocolRecord.authority,
      requireCurrent: () {},
    ),
  );
  final unsigned = <String, dynamic>{
    'body': {
      'v': 1,
      'binding': binding,
      'epoch': 1,
      'previous': '00' * 32,
      'owner_key': await keys.ownerPublicKey(),
      'connector': await connectorKeys.create(),
      'devices': [device],
    },
    'signer': 'owner',
  };
  final list = {
    ...unsigned,
    'signature': hex(
      (await keys.sign([
        ...domain('device-list'),
        ...canonical(unsigned),
      ], owner: true)).bytes,
    ),
  };
  await state.transaction(
    (s) => pinDeviceList(s, list, unsigned['body']['owner_key'] as String),
  );
  return state;
}

final class _PairingTopologyRelay extends _OwnershipRelay {
  _PairingTopologyRelay(this.client);
  final HermesRelayClient client;
  @override
  Future<List<HermesRelayGateway>> listActiveGateways() =>
      client.listActiveGateways();
  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) =>
      client.listChannels(gatewayId);
}

final class _ManagementRelay
    implements HermesRelayTransport, HermesRelayManagementTransport {
  _ManagementRelay({
    this.holdCreate = false,
    this.holdFirstEnrollment = false,
    this.enrollmentFailure,
  });

  final bool holdCreate;
  final bool holdFirstEnrollment;
  HermesRelayTransportException? enrollmentFailure;
  final createStarted = Completer<void>();
  final _createRelease = Completer<void>();
  final enrollmentStarted = Completer<void>();
  final _enrollmentRelease = Completer<void>();
  int createCalls = 0;
  int listCalls = 0;
  int enrollmentCalls = 0;
  int archiveCalls = 0;
  int deleteChannelCalls = 0;
  int revokeCalls = 0;
  List<HermesRelayManagementGateway> managementGateways = const [];
  final List<String> channelRequests = [];
  HermesRelayTransportException? channelFailure;
  HermesRelayTransportException? laterChannelFailure;
  void Function()? beforeChannelFailure;

  void releaseCreate() {
    if (!_createRelease.isCompleted) _createRelease.complete();
  }

  void releaseEnrollment() {
    if (!_enrollmentRelease.isCompleted) _enrollmentRelease.complete();
  }

  @override
  Future<HermesRelayManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) async {
    createCalls++;
    if (!createStarted.isCompleted) createStarted.complete();
    if (holdCreate) await _createRelease.future;
    return _channel(gatewayId: gatewayId, displayName: displayName);
  }

  @override
  Future<HermesRelayManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async => _channel(
    gatewayId: gatewayId,
    channelId: channelId,
    displayName: displayName,
  );

  @override
  Future<HermesRelayManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    archiveCalls++;
    return _channel(
      gatewayId: gatewayId,
      channelId: channelId,
      archived: archived,
    );
  }

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) async {
    deleteChannelCalls++;
  }

  @override
  Future<void> revokeGateway(String gatewayId) async {
    revokeCalls++;
  }

  @override
  Future<HermesRelayEnrollmentCode> issueEnrollmentCode() async {
    enrollmentCalls++;
    final failure = enrollmentFailure;
    if (holdFirstEnrollment && enrollmentCalls == 1) {
      if (!enrollmentStarted.isCompleted) enrollmentStarted.complete();
      await _enrollmentRelease.future;
    }
    if (failure != null) throw failure;
    return HermesRelayEnrollmentCode(
      code: 'opaque-code',
      expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
    );
  }

  @override
  Future<List<HermesRelayManagementGateway>> listManagementGateways() async {
    listCalls++;
    return managementGateways;
  }

  @override
  Future<List<HermesRelayManagementChannel>> listManagementChannels(
    String gatewayId,
  ) async {
    channelRequests.add(gatewayId);
    if (gatewayId == 'gateway-one' && channelFailure != null) {
      beforeChannelFailure?.call();
      throw channelFailure!;
    }
    if (gatewayId == 'gateway-two' && laterChannelFailure != null) {
      throw laterChannelFailure!;
    }
    return const [];
  }

  HermesRelayManagementChannel _channel({
    required String gatewayId,
    String channelId = '30000000-0000-4000-8000-000000000001',
    String displayName = 'General',
    bool archived = false,
  }) => HermesRelayManagementChannel(
    gatewayId: gatewayId,
    channelId: channelId,
    displayName: displayName,
    archived: archived,
    home: false,
    createdAt: DateTime.utc(2026, 9, 7),
  );

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async => const [];

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {}

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {}

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async =>
      const [];

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) => throw UnimplementedError();

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) => throw UnimplementedError();

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {}

  @override
  Future<HermesRelayDevice> registerDevice(String gatewayId, String deviceId) =>
      throw UnimplementedError();

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) => throw UnimplementedError();
}

final class _AlwaysFreshRelayAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'fresh-test-bearer';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {}
}

final class _GuardBackedRelayAuth implements HermesRelayAuthSession {
  const _GuardBackedRelayAuth(this.guard);

  final SyncIdentityGuard guard;

  @override
  String? currentAccessToken() => 'fresh-test-bearer';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {
    guard.requireOwnedAuthenticatedPartition();
  }
}

final class _MutableRelayAuth implements HermesRelayAuthSession {
  _MutableRelayAuth({required this.refreshes, required this.bearer});

  bool refreshes;
  String? bearer;

  @override
  String? currentAccessToken() => bearer;

  @override
  Future<bool> ensureValidToken() async => refreshes;

  @override
  void verifyIdentity() {}
}

final class _CountingEnrollmentAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = [];
  int enrollmentPostCalls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    if (path.endsWith('/enrollment-tokens')) {
      enrollmentPostCalls++;
      return ResponseBody.fromString(
        jsonEncode({
          'enrollmentToken': 'active-test-code',
          'expiresAt':
              DateTime.utc(2026, 9, 7, 12, 5).millisecondsSinceEpoch ~/ 1000,
        }),
        201,
        headers: const {
          'content-type': ['application/json'],
        },
      );
    }
    if (path.endsWith('/gateways')) {
      return ResponseBody.fromString(
        jsonEncode({'gateways': const <Object>[]}),
        200,
        headers: const {
          'content-type': ['application/json'],
        },
      );
    }
    return ResponseBody.fromString('', 204);
  }

  @override
  void close({bool force = false}) {}
}

final class _HeldManagementSuccessAdapter implements HttpClientAdapter {
  _HeldManagementSuccessAdapter({
    required this.channelGatewayId,
    this.secondGateway,
    this.fault,
    this.firstGateway = 'gateway-one',
    this.holdChannels = false,
  });
  final bool holdChannels;
  int channelStatus = 200;
  int enrollmentStatus = 201;
  String? enrollmentError;
  int gatewayListStatus = 200;
  String? gatewayListError;
  bool gatewayListTimesOut = false;
  final channelsStarted = Completer<void>();
  final _channelsRelease = Completer<void>();

  void releaseChannels() {
    if (!_channelsRelease.isCompleted) _channelsRelease.complete();
  }

  final String firstGateway;
  final String? secondGateway;
  String? fault;
  String? faultGateway;

  final String channelGatewayId;
  final List<RequestOptions> requests = [];
  final Completer<void> responseStarted = Completer<void>();
  final Completer<void> _responseRelease = Completer<void>();

  void releaseResponse() {
    if (!_responseRelease.isCompleted) _responseRelease.complete();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (!responseStarted.isCompleted) responseStarted.complete();
    await _responseRelease.future;
    final path = options.uri.path;
    final method = options.method;
    Object? body;
    var status = 200;
    if (path.endsWith('/enrollment-tokens')) {
      status = enrollmentStatus;
      body = status == 201
          ? {
              'enrollmentToken': 'must-stay-private-after-ownership-loss',
              'expiresAt': 1788266396,
            }
          : {
              'error':
                  enrollmentError ??
                  (status == 409 ? 'account_deleting' : 'unauthorized'),
            };
    } else if (path.endsWith('/gateways') &&
        method == 'GET' &&
        (gatewayListTimesOut || gatewayListStatus != 200)) {
      if (gatewayListTimesOut) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      }
      status = gatewayListStatus;
      body = {'error': gatewayListError ?? 'internal_error'};
    } else if (path.endsWith('/gateways') && method == 'GET') {
      body = {
        'gateways': [
          {
            'gatewayId': firstGateway,
            'state': fault == 'malformed_gateway' ? 'prepared' : 'active',
            'connected': true,
            'createdAt': 1788266096000,
            'channelCount': 1,
            'deviceCount': 1,
            'queuedMessageCount': 0,
            'undeliveredEventCount': 0,
            'undeliveredBytes': 0,
          },
          if (secondGateway != null)
            {
              'gatewayId': secondGateway,
              'state': 'active',
              'connected': true,
              'createdAt': 1788266096000,
              'channelCount': 1,
              'deviceCount': 1,
              'queuedMessageCount': 0,
              'undeliveredEventCount': 0,
              'undeliveredBytes': 0,
            },
        ],
      };
    } else if (path.endsWith('/channels') && method == 'GET') {
      if (holdChannels) {
        if (!channelsStarted.isCompleted) channelsStarted.complete();
        await _channelsRelease.future;
      }
      if (channelStatus == 404) {
        return ResponseBody.fromString(
          jsonEncode({'error': 'gateway_not_found'}),
          404,
          headers: const {
            'content-type': ['application/json'],
          },
        );
      }
      final id = options.uri.pathSegments[3];
      if (id == (faultGateway ?? firstGateway) && fault == 'timeout') {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      }
      if (id == (faultGateway ?? firstGateway) &&
          (fault == 'http_409' || fault == 'http_500')) {
        status = fault == 'http_409' ? 409 : 500;
        body = {
          'error': fault == 'http_409' ? 'downgrade_refused' : 'internal_error',
        };
      } else {
        body = {
          'channels': [
            {
              ..._channel(),
              if (secondGateway != null) 'gatewayId': id,
              if (id == (faultGateway ?? firstGateway) &&
                  fault == 'malformed_channels')
                'createdAt': 'invalid',
            },
          ],
        };
      }
    } else if (path.endsWith('/channels') && method == 'POST') {
      status = 201;
      body = _channel(
        displayName: (options.data as Map)['displayName'] as String,
      );
    } else if (method == 'PATCH') {
      final data = options.data as Map;
      body = _channel(
        displayName: data['displayName'] as String? ?? 'General',
        archived: data['archived'] as bool? ?? false,
      );
    } else if (method == 'DELETE') {
      status = 204;
    } else {
      throw StateError('unexpected management request');
    }
    return ResponseBody.fromString(
      status == 204 ? '' : jsonEncode(body),
      status,
      headers: const {
        'content-type': ['application/json'],
      },
    );
  }

  Map<String, Object?> _channel({
    String displayName = 'General',
    bool archived = false,
  }) => {
    'gatewayId': channelGatewayId,
    'channelId': '30000000-0000-4000-8000-000000000001',
    'displayName': displayName,
    'archived': archived,
    'home': !archived,
    'createdAt': 1788266096000,
  };

  @override
  void close({bool force = false}) {}
}

final class _ProviderManualTimer implements Timer {
  Duration? duration;
  void Function()? callback;
  bool _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;
}

final class _HeldPromptAcceptanceUpdateInterceptor extends QueryInterceptor {
  final _entered = <int, Completer<void>>{
    1: Completer<void>(),
    2: Completer<void>(),
  };
  final _release = <int, Completer<void>>{
    1: Completer<void>(),
    2: Completer<void>(),
  };
  int calls = 0;

  Completer<void> entered(int call) => _entered[call]!;

  void release(int call) {
    final release = _release[call]!;
    if (!release.isCompleted) release.complete();
  }

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('hermes_message_prompt_states') &&
        statement.contains('pending_answer_id') &&
        statement.contains('pending_retry_count') &&
        !statement.contains('pending_attempt_fence')) {
      calls++;
      final call = calls;
      _entered[call]?.complete();
      final release = _release[call];
      if (release != null) await release.future;
      if (call == 1) {
        throw StateError('controlled first prompt publication failure');
      }
    }
    return executor.runUpdate(statement, args);
  }
}

Future<int> _seedProviderPrompt(
  HermesMessengerRepository repository,
  AppDatabase database,
) async {
  await repository.applyRemoteEventBatch(
    gatewayId: 'gateway-one',
    nextCursor: 2,
    events: [
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: '30000000-0000-4000-8000-000000000001',
        eventId: 'provider-prompt-event',
        relayMessageId: 'provider-prompt-message',
        sequence: 2,
        direction: HermesMessageDirection.inbound,
        text: 'Allow this action?',
        createdAt: DateTime.utc(2026, 9, 9),
        prompt: HermesPrompt(
          body: 'Allow this action?',
          promptId: 'abcdef.12345678',
          kind: HermesPromptKind.approval,
          options: const [
            HermesPromptOption(
              id: 'once',
              label: 'Allow Once',
              style: HermesPromptOptionStyle.primary,
            ),
            HermesPromptOption(
              id: 'deny',
              label: 'Deny',
              style: HermesPromptOptionStyle.danger,
            ),
          ],
          state: HermesPromptState.open,
          ownerEvidence: HermesPromptOwnerEvidence.matching,
          selectedOptionId: null,
        ),
      ),
    ],
  );
  return (await database.select(database.messages).get())
      .singleWhere((message) => message.content == 'Allow this action?')
      .id;
}

final class _TerminalRelayAdapter implements HttpClientAdapter {
  _TerminalRelayAdapter(
    this.terminalCode, {
    this.terminalCreate = false,
    this.terminalAction = false,
    this.terminalDeletePush = false,
    this.gatewayCount = 1,
    this.channelCount = 1,
    this.holdAcceptedAction = false,
    this.createStatusCode,
    this.holdEnrollment = false,
    this.controls = false,
  });

  final String terminalCode;
  final bool terminalCreate;
  final bool terminalAction;
  final bool terminalDeletePush;
  final int gatewayCount;
  final int channelCount;
  final bool holdAcceptedAction;
  final int? createStatusCode;
  final bool holdEnrollment;
  final bool controls;
  final List<RequestOptions> requests = [];
  final Completer<void> createStarted = Completer<void>();
  final Completer<void> _createRelease = Completer<void>();
  final Completer<void> actionStarted = Completer<void>();
  final Completer<void> _actionRelease = Completer<void>();
  final Completer<void> deletePushStarted = Completer<void>();
  final Completer<void> _deletePushRelease = Completer<void>();
  final Completer<void> enrollmentStarted = Completer<void>();
  final Completer<void> _enrollmentRelease = Completer<void>();
  int listGatewayCalls = 0;
  int deletePushTokenCalls = 0;
  int putPushTokenCalls = 0;
  int submitActionCalls = 0;

  int get requestCount => requests.length;

  void releaseCreate() {
    if (!_createRelease.isCompleted) _createRelease.complete();
  }

  void releaseAction() {
    if (!_actionRelease.isCompleted) _actionRelease.complete();
  }

  void releaseDeletePush() {
    if (!_deletePushRelease.isCompleted) _deletePushRelease.complete();
  }

  void releaseEnrollment() {
    if (!_enrollmentRelease.isCompleted) _enrollmentRelease.complete();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    final method = options.method;
    var status = 200;
    Object? body;
    if (path.endsWith('/protocol')) {
      body = {
        'protocolVersion': 2,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
          if (controls) 'interactive_prompts',
          if (controls) 'live_stop',
        ],
        'actions': [
          'send_text',
          if (controls) 'answer_prompt',
          if (controls) 'stop_run',
        ],
        'eventTypes': ['message_created', 'message_edited'],
      };
    } else if (path.endsWith('/enrollment-tokens')) {
      if (holdEnrollment) {
        if (!enrollmentStarted.isCompleted) enrollmentStarted.complete();
        await _enrollmentRelease.future;
      }
      status = 409;
      body = {'error': terminalCode};
    } else if (path.endsWith('/gateways')) {
      listGatewayCalls++;
      body = {
        'gateways': [
          for (var index = 1; index <= gatewayCount; index++)
            {
              'gatewayId': index == 1 ? 'gateway-one' : 'gateway-two',
              'state': 'active',
              'connected': true,
              'createdAt': 1788244496000,
              'channelCount': 1,
              'deviceCount': 1,
              'queuedMessageCount': 0,
              'undeliveredEventCount': 0,
              'undeliveredBytes': 0,
            },
        ],
      };
    } else if (path.endsWith('/channels') && method == 'GET') {
      body = {
        'channels': [
          for (var index = 1; index <= channelCount; index++)
            _managementChannel(
              channelId: switch (index) {
                1 => '30000000-0000-4000-8000-000000000001',
                2 => '30000000-0000-4000-8000-000000000002',
                3 => '30000000-0000-4000-8000-000000000003',
                _ => '30000000-0000-4000-8000-000000000004',
              },
              displayName: 'Helper $index',
            ),
        ],
      };
    } else if (path.endsWith('/channels') && method == 'POST') {
      if (!createStarted.isCompleted) createStarted.complete();
      await _createRelease.future;
      if (createStatusCode != null) {
        status = createStatusCode!;
        body = {'error': 'authorization_rejected'};
      } else if (terminalCreate) {
        status = 409;
        body = {'error': terminalCode};
      } else {
        status = 201;
        body = _managementChannel(
          displayName: (options.data as Map)['displayName'] as String,
        );
      }
    } else if (path.endsWith('/devices')) {
      status = 201;
      body = {
        'protocolVersion': 2,
        'deviceId': '11111111-1111-4111-8111-111111111111',
        'createdAt': 1788244496000,
        'deviceGeneration': '22222222-2222-4222-8222-222222222222',
      };
    } else if (path.endsWith('/capability-profile')) {
      final request = options.data;
      body = {
        'protocolVersion': 2,
        'deviceId': '11111111-1111-4111-8111-111111111111',
        'deviceGeneration': '22222222-2222-4222-8222-222222222222',
        'capabilityRevision': 4,
        'capabilities': controls
            ? ['interactive_prompts', 'live_stop']
            : const <String>[],
        if (method == 'PUT') 'changed': false,
      };
      if (method == 'PUT' && request is Map) {
        body = {
          ...(body as Map<String, Object?>),
          'capabilityRevision': request['expectedRevision'],
          'capabilities': request['capabilities'],
        };
      }
    } else if (path.endsWith('/actions')) {
      submitActionCalls++;
      if (terminalAction || holdAcceptedAction) {
        if (!actionStarted.isCompleted) actionStarted.complete();
        await _actionRelease.future;
      }
      if (terminalAction) {
        status = 409;
        body = {'error': terminalCode};
      } else {
        final request = options.data as Map;
        if (request['type'] == 'answer_prompt') {
          status = 202;
          body = {
            'protocolVersion': 2,
            'type': 'prompt_answer_accepted',
            'gatewayId': 'gateway-one',
            'channelId': request['channelId'],
            'promptMessageId': request['promptMessageId'],
            'promptId': request['promptId'],
            'answerId': request['answerId'],
            'optionId': request['optionId'],
            'state': 'submitted',
            'bufferId': 'prompt-buffer-$submitActionCalls',
            'eventId': 'prompt-event-$submitActionCalls',
            'sequence': submitActionCalls + 1,
          };
        } else if (request['type'] == 'stop_run') {
          status = 202;
          body = {
            'protocolVersion': 2,
            'type': 'stop_requested',
            'gatewayId': 'gateway-one',
            'channelId': request['channelId'],
            'clientActionId': request['clientActionId'],
            'state': 'requested',
          };
        } else {
          status = 201;
          body = {
            'protocolVersion': 2,
            'type': 'message_accepted',
            'gatewayId': 'gateway-one',
            'channelId': request['channelId'],
            'messageId': request['clientMessageId'],
            'bufferId': 'buffer-$submitActionCalls',
            'eventId': 'outbox-event-$submitActionCalls',
            'sequence': submitActionCalls + 1,
          };
        }
      }
    } else if (path.endsWith('/events')) {
      final after = int.parse(options.uri.queryParameters['after']!);
      final sequence = after + 1;
      body = after == 0
          ? {
              'protocolVersion': 2,
              'kind': 'events',
              'deviceGeneration': '22222222-2222-4222-8222-222222222222',
              'events': [
                {
                  'eventId': 'event-$sequence',
                  'sequence': sequence,
                  'createdAt': 1788244496000,
                  'type': 'message_created',
                  'gatewayId': 'gateway-one',
                  'channelId': '30000000-0000-4000-8000-000000000001',
                  'messageId': 'message-$sequence',
                  'direction': 'hermes_to_app',
                  'content': 'test reply',
                  'metadata': {
                    'version': 1,
                    'contentKind': 'text',
                    'textFormat': 'plain',
                  },
                },
              ],
              'nextCursor': sequence,
            }
          : {
              'protocolVersion': 2,
              'kind': 'empty',
              'deviceGeneration': '22222222-2222-4222-8222-222222222222',
              'events': const <Object?>[],
              'nextCursor': after,
            };
    } else if (path.endsWith('/ack')) {
      body = {
        'protocolVersion': 2,
        'deviceGeneration': '22222222-2222-4222-8222-222222222222',
        'throughCursor': (options.data as Map)['throughCursor'],
      };
    } else if (path.endsWith('/push-token') && method == 'PUT') {
      putPushTokenCalls++;
      status = 204;
    } else if (path.endsWith('/push-token') && method == 'DELETE') {
      deletePushTokenCalls++;
      if (terminalDeletePush && deletePushTokenCalls == 1) {
        if (!deletePushStarted.isCompleted) deletePushStarted.complete();
        await _deletePushRelease.future;
        status = 409;
        body = {'error': terminalCode};
      } else {
        status = 204;
      }
    } else {
      status = 204;
    }
    return ResponseBody.fromString(
      status == 204 ? '' : jsonEncode(body),
      status,
      headers: const {
        'content-type': ['application/json'],
      },
    );
  }

  Map<String, Object?> _managementChannel({
    String channelId = '30000000-0000-4000-8000-000000000001',
    String displayName = 'General',
  }) => {
    'gatewayId': 'gateway-one',
    'channelId': channelId,
    'displayName': displayName,
    'archived': false,
    'home': true,
    'createdAt': 1788244496000,
  };

  @override
  void close({bool force = false}) {}
}

final class _TerminalSocketConnector implements HermesRelaySocketConnector {
  final List<_TerminalSocket> sockets = [];

  int get connectCalls => sockets.length;
  int get closedSocketCount =>
      sockets.where((socket) => socket.closeCalls > 0).length;

  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) {
    final socket = _TerminalSocket();
    sockets.add(socket);
    return socket;
  }
}

final class _TerminalSocket implements HermesRelayLiveSocket {
  final StreamController<Object?> _frames = StreamController<Object?>();
  int closeCalls = 0;

  @override
  Stream<Object?> get frames => _frames.stream;

  @override
  Future<void> get ready async {}

  @override
  Future<void> close() async {
    closeCalls++;
    if (!_frames.isClosed) await _frames.close();
  }
}

final class _ControllablePushTokenSource implements HermesPushTokenSource {
  final StreamController<HermesPushToken?> _changes =
      StreamController<HermesPushToken?>.broadcast();

  @override
  Future<HermesPushToken?> currentToken() async =>
      const HermesPushToken(HermesPushProvider.fcm, 'initial-test-token');

  @override
  Stream<HermesPushToken?> get tokenChanges => _changes.stream;

  void emit(HermesPushToken token) => _changes.add(token);

  Future<void> close() => _changes.close();
}

final class _EmptyRepository implements HermesMessengerRepository {
  @override
  Future<void> setBookmarkedLocally(
    int conversationId, {
    required bool bookmarked,
  }) async {}

  @override
  Future<void> setFolderLocally(
    int conversationId, {
    required int? folderId,
  }) async {}

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => const Stream.empty();

  @override
  Stream<Set<String>> watchAutomaticOutboxGatewayIds() =>
      Stream.value(const <String>{});

  @override
  Stream<List<Message>> watchConversationMessages(int conversationId) =>
      const Stream.empty();

  @override
  Future<void> deleteConversationLocally(int conversationId) =>
      throw UnimplementedError();

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => throw UnimplementedError();

  @override
  Future<void> renameConversationLocally(int conversationId, String title) =>
      throw UnimplementedError();

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) => throw UnimplementedError();

  @override
  Future<void> applyConfirmedChannelRename({
    required int conversationId,
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Stream<Set<String>> watchPendingGatewayIds() => const Stream.empty();

  @override
  Future<void> advanceAcknowledgedCursor({
    required String gatewayId,
    required int cursor,
  }) => throw UnimplementedError();

  @override
  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) => throw UnimplementedError();

  @override
  Future<HermesConversationBinding> bindChannel({
    required String gatewayId,
    required String localDeviceId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<HermesGatewayDeliverySnapshot?> loadGatewayDeliverySnapshot(
    String gatewayId,
  ) => throw UnimplementedError();

  @override
  Future<void> markOutboxItemAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  }) => throw UnimplementedError();

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) => throw UnimplementedError();

  @override
  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot) async {}

  @override
  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  }) async => const HermesOutboxClaimBatch(attempts: []);

  @override
  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) async => false;

  @override
  Future<void> recoverInterruptedOutbox() async {}

  @override
  Future<void> retryMessage(int localMessageId) => throw UnimplementedError();

  @override
  Future<void> cancelMessage(int localMessageId) => throw UnimplementedError();

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      throw UnimplementedError();
}

final class _IosTokenPlatform implements HermesIosApnsPlatform {
  final calls = <String>[];
  final changes = StreamController<Object?>.broadcast();
  void emit(String environment) => changes.add({
    'type': 'token',
    'token': {
      'provider': 'apns',
      'value': '0123456789abcdef',
      'environment': environment,
      'topic': 'com.marko.unboundchat',
    },
  });
  @override
  Stream<Object?> get events => changes.stream;
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    calls.add(method);
    return {
      'provider': 'apns',
      'value': '0123456789abcdef',
      'environment': 'sandbox',
      'topic': 'com.marko.unboundchat',
    };
  }

  @override
  Future<void> dispose() => changes.close();
}

Uri? _relayUri({
  required String environment,
  required String relayUrl,
  required bool storeBuild,
}) => hermesRelayBaseUriFromRuntimeConfiguration(
  environment: environment,
  relayUrl: relayUrl,
  storeBuild: storeBuild,
  profile: environment == 'staging'
      ? DeploymentFixtures.staging
      : DeploymentFixtures.production,
);
bool _mediaAllowed({
  required bool stagingRequested,
  required bool android,
  required String environment,
  required String relayUrl,
  required bool storeBuild,
}) => hermesMediaAllowed(
  stagingRequested: stagingRequested,
  canPick: android,
  environment: environment,
  relayUrl: relayUrl,
  storeBuild: storeBuild,
  profile: environment == 'staging'
      ? DeploymentFixtures.staging
      : DeploymentFixtures.production,
);
