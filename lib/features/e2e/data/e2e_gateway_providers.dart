// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../services/hermes/hermes_e2e_gateway_store.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/hermes/hermes_relay_providers.dart'
    show hermesAndroidFcmBridgeProvider, hermesPreviewRegistrationProvider;
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'hermes_binding_migration_registry_provider.dart';
import 'hermes_migration_store.dart';

/// Retains an explicit storage failure even when runtime startup cannot finish.
final e2eProtocolStateFailureProvider = StreamProvider.autoDispose
    .family<ProtocolStateLimitException?, String>((ref, binding) {
      return SecureProtocolStore.watchFailures(
        ref.watch(localDataIdentityProvider),
        binding,
      );
    });

/// Only this device's new protected route commit opens a short recovery window.
/// It is deliberately not restored from storage or renewed by route refreshes.
final recentAgentEnrollmentsProvider = Provider<RecentAgentEnrollments>((ref) {
  ref.watch(localDataIdentityProvider);
  final enrollments = RecentAgentEnrollments();
  ref.onDispose(enrollments.dispose);
  return enrollments;
});

final class RecentAgentEnrollments {
  final _pending = <String, Timer>{};

  void enrolled(String binding) {
    finish(binding);
    _pending[binding] = Timer(const Duration(seconds: 60), () {
      _pending.remove(binding);
    });
  }

  bool isPending(String binding) => _pending.containsKey(binding);

  void finish(String binding) => _pending.remove(binding)?.cancel();

  void dispose() {
    for (final timer in _pending.values) {
      timer.cancel();
    }
    _pending.clear();
  }
}

/// Local authority works in Guest too, without constructing a Supabase client.
final hermesE2eGatewayStoreProvider = Provider<HermesE2eGatewayStore>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final enrollments = ref.watch(recentAgentEnrollmentsProvider);
  var active = true;
  ref.onDispose(() => active = false);
  return HermesE2eGatewayStore(
    identity: identity,
    bindingMigrations: ref.watch(hermesBindingMigrationRegistryProvider),
    onEnrolled: enrollments.enrolled,
    requireCurrent: () {
      if (!active ||
          !ref.mounted ||
          ref.read(localDataIdentityProvider) != identity ||
          ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw const HermesRuntimeNotReadyException(
          LocalDataWorkAdmissionException(),
        );
      }
    },
  );
});

/// Partition-owned discovery of registration debt, separate from consent and
/// the signed pairing result. Startup can finish a pin without another invite.
final consolePairingInstallationJournalProvider =
    Provider<ConsolePairingInstallationJournal>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final gateways = ref.watch(hermesE2eGatewayStoreProvider);
      SecureProtocolStore protocol(String binding) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        requireCurrent: gateways.requireCurrent,
      );
      return ConsolePairingInstallationJournal(
        journal: protocol('gw-console-pairing-local'),
        protocol: protocol,
        install: (state, entry) async {
          gateways.requireCurrent();
          final binding = state.binding;
          final previews = ref.read(hermesAndroidFcmBridgeProvider);
          final registration = ref.exists(hermesPreviewRegistrationProvider)
              ? ref.read(hermesPreviewRegistrationProvider)
              : null;
          registration?.removeGateway(binding);
          await previews?.clearPreviewCredential(gatewayId: binding);
          gateways.requireCurrent();
          await gateways.paired(
            state,
            url: entry['url'] as String,
            routing: entry['routing'] as String,
            legacySource: entry['legacySource'] as String?,
          );
          gateways.requireCurrent();
          if (entry['legacySource'] case final String source) {
            await ref
                .read(hermesMigrationStoreProvider)
                .record(source, binding);
          }
        },
      );
    });

final class ConsolePairingInstallationJournal {
  ConsolePairingInstallationJournal({
    required this.journal,
    required this.protocol,
    required this.install,
  });
  final SecureProtocolStore journal;
  final SecureProtocolStore Function(String binding) protocol;
  final Future<void> Function(SecureProtocolStore, Map<String, dynamic>)
  install;
  Future<void> _pending = Future.value();

  Future<void> _serial(Future<void> Function() action) async {
    final previous = _pending;
    final done = Completer<void>();
    _pending = done.future;
    try {
      await previous;
      await action();
    } finally {
      done.complete();
    }
  }

  // PairingController owns diagnostics if this pre-consent write fails.
  Future<void> save({
    required String binding,
    required String pairId,
    required String url,
    required String routing,
    String? legacySource,
  }) async {
    // Reclaim terminal attempts before admission; cancelled comparisons must
    // not eventually fill the bounded discovery journal.
    await recover();
    await _serial(() async {
      requireBinding(binding);
      final entry = {
        'pairId': pairId,
        'url': url,
        'routing': routing,
        'legacySource': ?legacySource,
      };
      _validate(entry);
      await journal.transaction((state) async {
        final entries =
            state.putIfAbsent('installations', () => <String, dynamic>{})
                as Map;
        entries[binding] = entry;
        if (entries.length > 256) protocolFail('limit_exceeded');
      });
    });
  }

  void _validate(Map<String, dynamic> entry) {
    exact(entry, [
      'pairId',
      'url',
      'routing',
      if (entry.containsKey('legacySource')) 'legacySource',
    ]);
    requireHex(entry['pairId'], 16);
    validateHermesMailboxUrl(entry['url'] as String);
    if (!['embedded', 'hosted'].contains(entry['routing'])) {
      protocolFail('invalid_shape');
    }
    if (entry['legacySource'] != null) requireBinding(entry['legacySource']);
  }

  Future<void> _clear(String binding, String pairId) =>
      journal.transaction((state) async {
        final entries = state['installations'] as Map?;
        if (entries?[binding]?['pairId'] == pairId) entries?.remove(binding);
      });

  /// An entry supplies discovery only. The exact paired receipt and current
  /// local membership must already be committed in the protected binding.
  Future<void> recover({String? binding}) => _serial(() async {
    final watch = Stopwatch()..start();
    var count = 0;
    AppLogger.instance.event(
      LogEvents.apiHermesPairingStarted,
      fields: {'phase': LogValue.token('console_registration')},
    );
    try {
      final record = await journal.readRecord();
      final entries = protocolMap(
        record.snapshot?['installations'] ?? <String, dynamic>{},
      );
      if (binding != null && !entries.containsKey(binding)) {
        protocolFail('recovery_blocked');
      }
      for (final id in entries.keys) {
        if (binding != null && binding != id) continue;
        requireBinding(id);
        final entry = protocolMap(entries[id]);
        _validate(entry);
        final pairId = entry['pairId'] as String;
        final state = protocol(id);
        final saved = await state.readRecord();
        if (saved.state == ProtocolRecordState.retired) {
          await _clear(id, pairId);
          if (binding != null) protocolFail('recovery_blocked');
          continue;
        }
        final snapshot = saved.snapshot;
        final receipts = (snapshot?['pairs'] as List? ?? []).where(
          (row) => row['id'] == pairId && row['state'] == 'paired',
        );
        if (receipts.isEmpty) {
          final terminal = (snapshot?['pairs'] as List? ?? []).any(
            (row) =>
                row['id'] == pairId &&
                ['cancelled', 'expired'].contains(row['state']),
          );
          if (terminal) await _clear(id, pairId);
          if (binding != null) protocolFail('recovery_blocked');
          continue;
        }
        if (receipts.length != 1 || snapshot?['mode'] != 'e2e_v1') {
          protocolFail('recovery_blocked');
        }
        final list = protocolMap(snapshot!['list']);
        final receipt = protocolMap(receipts.single['receipt']);
        if (receipt['body']['binding'] != id) protocolFail('untrusted_signer');
        await verifyDeviceList(receipt, list['body']['owner_key'] as String);
        final device = await BindingKeys(
          state.related(ProtocolRecord.authority),
        ).publicDevice();
        final members = list['body']['devices'] as List;
        if (!members.any(
          (member) => [
            'id',
            'key_id',
            'sign_key',
            'enc_key',
          ].every((key) => member[key] == device[key]),
        )) {
          protocolFail('recovery_blocked');
        }
        await install(state, entry);
        await _clear(id, pairId);
        count++;
      }
      AppLogger.instance.event(
        LogEvents.apiHermesPairingOk,
        fields: {
          'phase': LogValue.token('console_registration'),
          'count': LogValue.count(count),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesPairingTimedOut
            : LogEvents.apiHermesPairingFailed,
        fields: {
          'phase': LogValue.token('console_registration'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.asyncReadFailed,
          ),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      rethrow;
    }
  });
}

// Startup cleanup belongs to the store owner, not to each route snapshot.
// Joining its futures also prevents a refresh from publishing before cleanup.
final _startupBindingSweepsProvider = Provider<Map<String, Future<void>>>((
  ref,
) {
  ref.watch(localDataIdentityProvider);
  ref.watch(hermesE2eGatewayStoreProvider);
  return {};
});

/// Protected mode pins. A failed read remains an error, never a legacy default.
/// Local snapshots recover through watched access changes or route refresh.
/// Timer retries would hide their settled failure behind a loading future.
final hermesE2eGatewaysProvider = FutureProvider<Map<String, dynamic>>((
  ref,
) async {
  final identity = ref.watch(localDataIdentityProvider);
  // Route discovery retries when sign-in publishes the ready partition, even
  // when its earlier protected read failed during the cutover.
  final access = ref.watch(localDataPartitionAccessProvider);
  final store = ref.watch(hermesE2eGatewayStoreProvider);
  final installations = ref.watch(consolePairingInstallationJournalProvider);
  final sweeps = ref.watch(_startupBindingSweepsProvider);
  String? cleaningBinding;
  try {
    if (access != LocalDataPartitionAccess.ready) {
      throw const HermesRuntimeNotReadyException(
        LocalDataWorkAdmissionException(),
      );
    }
    // Invalidation can run disposal before a paused provider rebuilds.
    // Its old Ref may still report mounted during that interval.
    var disposed = false;
    StreamSubscription<void>? changes;
    ref.onDispose(() {
      disposed = true;
      unawaited(changes?.cancel());
    });
    await installations.recover();
    if (disposed) return const {};
    // Recovery may publish a route itself. Observe subsequent changes, then
    // read the registry, so that publication cannot invalidate this startup.
    changes = store.routeChanges.listen((_) {
      if (ref.mounted) ref.invalidateSelf();
    });
    final routes = await store.gateways();
    sweeps.removeWhere((id, _) => !routes.containsKey(id));
    for (final binding in routes.keys) {
      cleaningBinding = binding;
      final work = sweeps.putIfAbsent(
        binding,
        () => sweepTrustedAddSecrets(
          SecureProtocolStore(
            identity: identity,
            binding: binding,
            requireCurrent: store.requireCurrent,
          ),
          startup: true,
        ),
      );
      try {
        await work;
      } on Object {
        if (identical(sweeps[binding], work)) unawaited(sweeps.remove(binding));
        rethrow;
      }
    }
    return routes;
  } on Object catch (error) {
    trustedAddEvent(
      'startup_cleanup_unknown',
      error: error,
      binding: cleaningBinding,
    );
    rethrow;
  }
}, retry: (_, _) => null);
