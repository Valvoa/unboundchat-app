// SPDX-License-Identifier: MIT
import '../../core/async/bounded.dart';
import '../../core/utils/log_ref.dart';
import '../e2e/protocol/protocol.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_e2e_gateway_store.dart';

/// Account metadata affects list visibility only, never transport authority.
/// No advisory preferences or remote row can create a protected migration pin.
final class HermesBindingMigrationRegistry {
  HermesBindingMigrationRegistry({
    required this.ownerId,
    required this.requireCurrent,
    required Future<List<Map<String, dynamic>>> Function() loadRows,
    required Future<void> Function(String legacy, String encrypted) seedRow,
    this.budget = const Duration(seconds: 5),
  }) : _loadRows = loadRows,
       _seedRow = seedRow;

  final String ownerId;
  final void Function() requireCurrent;
  final Duration budget;
  final Future<List<Map<String, dynamic>>> Function() _loadRows;
  final Future<void> Function(String, String) _seedRow;

  /// Null means unavailable, including partial or malformed responses. Callers
  /// must keep migration sources visible rather than reuse an old snapshot.
  Future<Map<String, String>?> associations(HermesE2eGatewayStore store) async {
    final watch = Stopwatch()..start();
    var live = true;
    void checkCurrent() {
      requireCurrent();
      if (!live) throw StateError('Registry read expired');
    }

    AppLogger.instance.event(
      LogEvents.apiHermesManagementStarted,
      fields: {'stage': LogValue.token('registry_read')},
    );
    final result = await boundedOr<Map<String, String>?>(
      _readAndSeed(store, checkCurrent),
      fallback: null,
      within: budget,
      onFailure: LogEvents.apiHermesManagementDegraded,
      fields: {
        'stage': LogValue.token('registry_read'),
        'reason': LogValue.token('registry_unavailable'),
      },
    );
    live = false;
    if (result != null) {
      AppLogger.instance.event(
        LogEvents.apiHermesManagementOk,
        fields: {
          'stage': LogValue.token('registry_read'),
          'count': LogValue.count(result.length),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    }
    return result;
  }

  Future<Map<String, String>> _readAndSeed(
    HermesE2eGatewayStore store,
    void Function() checkCurrent,
  ) async {
    checkCurrent();
    var rows = await _loadRows();
    checkCurrent();
    var records = _validated(rows);
    // Read provenance from the protected store itself. Callers cannot supply
    // source IDs from navigation, names, connectivity or advisory preferences.
    final pins = await store.protectedMigrationSources(ownerId: ownerId);
    checkCurrent();
    var seeded = false;
    for (final pin in pins.entries) {
      if (records.containsKey(pin.key)) continue;
      final seedWatch = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.apiHermesManagementStarted,
        fields: {
          'stage': LogValue.token('registry_seed'),
          'legacySourceRef': LogValue.ref(LogRef.gateway(pin.key)),
          'binding': LogValue.ref(LogRef.gateway(pin.value)),
        },
      );
      final saved = await boundedOr<bool>(
        _seed(pin.key, pin.value, checkCurrent),
        fallback: false,
        within: budget,
        onFailure: LogEvents.apiHermesManagementDegraded,
        fields: {
          'stage': LogValue.token('registry_seed'),
          'reason': LogValue.token('registry_seed_unavailable'),
          'legacySourceRef': LogValue.ref(LogRef.gateway(pin.key)),
          'binding': LogValue.ref(LogRef.gateway(pin.value)),
        },
      );
      checkCurrent();
      if (saved) {
        seeded = true;
        AppLogger.instance.event(
          LogEvents.apiHermesManagementOk,
          fields: {
            'stage': LogValue.token('registry_seed'),
            'durationMs': LogValue.elapsed(seedWatch.elapsed),
            'legacySourceRef': LogValue.ref(LogRef.gateway(pin.key)),
            'binding': LogValue.ref(LogRef.gateway(pin.value)),
          },
        );
      }
    }
    if (seeded) {
      // Conflict-ignore may have lost to a retraction on another device. Only
      // the account readback decides visibility; a seed never renews consent.
      rows = await _loadRows();
      checkCurrent();
      records = _validated(rows);
    }
    final active = <String, String>{
      for (final row in records.values)
        if (row['state'] == 'active')
          row['legacy_binding_id'] as String:
              row['encrypted_binding_id'] as String,
    };
    return active;
  }

  Future<bool> _seed(
    String legacy,
    String encrypted,
    void Function() checkCurrent,
  ) async {
    checkCurrent();
    await _seedRow(legacy, encrypted);
    checkCurrent();
    return true;
  }

  Map<String, Map<String, dynamic>> _validated(
    List<Map<String, dynamic>> rows,
  ) {
    final records = <String, Map<String, dynamic>>{};
    for (final row in rows) {
      final legacy = row['legacy_binding_id'];
      final encrypted = row['encrypted_binding_id'];
      requireBinding(legacy);
      requireBinding(encrypted);
      if (row['user_id'] != ownerId ||
          legacy == encrypted ||
          row['revision'] is! int ||
          (row['revision'] as int) < 1 ||
          !['active', 'retracted'].contains(row['state']) ||
          records.containsKey(legacy)) {
        throw const FormatException('binding_migration_record_invalid');
      }
      records[legacy as String] = row;
    }
    return records;
  }
}
