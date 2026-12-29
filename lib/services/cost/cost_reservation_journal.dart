// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../../core/local_data/local_data_identity.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../storage/secure_storage_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Billing evidence for one local operation, independent of transport status.
enum GenerationSettlementState {
  notDispatched,
  authoritativelyZero,
  settledPositive,
  dispatchedUnresolved,
}

/// No credentials or conversation content belongs in this record.
final class CostReservationJournalEntry {
  const CostReservationJournalEntry({
    required this.operationId,
    required this.provider,
    required this.modelId,
    required this.createdAt,
    this.amount,
    this.generationId,
  });

  final String operationId;
  final ApiProviderType provider;
  final String modelId;
  final DateTime createdAt;
  final double? amount;
  final String? generationId;

  Map<String, Object?> toJson() => {
    'operationId': operationId,
    'provider': provider.name,
    'modelId': modelId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'amount': amount,
    'generationId': generationId,
    'state': GenerationSettlementState.dispatchedUnresolved.name,
  };

  factory CostReservationJournalEntry.fromJson(Map<String, dynamic> json) {
    final operationId = json['operationId'];
    final modelId = json['modelId'];
    final generationId = json['generationId'];
    final amount = json['amount'];
    final createdAt = DateTime.tryParse(json['createdAt'] as String? ?? '');
    if (!json.containsKey('amount') ||
        !json.containsKey('generationId') ||
        operationId is! String ||
        operationId.isEmpty ||
        modelId is! String ||
        modelId.isEmpty ||
        (generationId != null &&
            (generationId is! String || generationId.isEmpty)) ||
        (amount != null &&
            (amount is! num || !amount.isFinite || amount < 0)) ||
        createdAt == null ||
        !createdAt.isUtc ||
        json['state'] != GenerationSettlementState.dispatchedUnresolved.name) {
      throw const FormatException('Invalid cost reservation');
    }
    return CostReservationJournalEntry(
      operationId: operationId,
      provider: ApiProviderType.values.byName(json['provider'] as String),
      modelId: modelId,
      createdAt: createdAt,
      amount: (amount as num?)?.toDouble(),
      generationId: generationId as String?,
    );
  }
}

/// Ledger-owned two-slot journal. The confirmed slot is never overwritten.
///
/// Dispatch waits for both the new slot and its pointer to be read back.
/// An interrupted pointer write selects either complete snapshot or fails
/// closed. A missing pointer beside either slot is not an empty journal.
final class CostReservationJournal {
  CostReservationJournal(this.storage, this.identity);

  static const storageName = 'cost_reservation_journal_v1';

  /// The ledger's seven-day hold bound also limits unreadable billing state.
  static const maxHoldAge = Duration(days: 7);
  static const maxRecords = 1024;
  static const maxBytes = 512 * 1024;
  final SecureStorageService storage;
  final LocalDataIdentity identity;
  int? _slot;
  bool recoveredFromCorruption = false;

  int _revision = 0;

  /// Loading never throws and inspects both slots before selecting a snapshot.
  /// A valid pointer selects its confirmed snapshot; otherwise adopt the newest
  /// integrity-checked snapshot and repair the pointer. Only absent slots with
  /// no pointer or uncertainty permit an empty fresh journal. Any unreadable
  /// slot blocks admission: its revision has no independent trusted copy, so
  /// even an unselected slot cannot be proved older than the adopted snapshot.
  /// Persist that uncertainty before pointer repair, including when no snapshot
  /// survives. Only the age bound clears unknown billing evidence; settling
  /// other readable holds cannot prove lost bills settled or clear this marker.
  /// Normal reconciliation still settles recoverable IDs. Lost evidence blocks for
  /// [maxHoldAge] from the separately stored firstSeenUnreadableAt, then both
  /// slots are rebuilt from the selected readable snapshot before removing the
  /// marker. A confirmed pointer takes precedence; otherwise the newest verified
  /// snapshot supplies known holds. Expiry never forgives these readable debts.
  /// Emit the expiry diagnostic before deleting the marker so storage failures
  /// cannot lose it. Delivery is at least once: a crash or failed delete can
  /// repeat this counts-only event; readers must handle duplicates idempotently.
  /// A bad/missing marker starts now; a backward clock never backdates it.
  Future<List<CostReservationJournalEntry>> read({DateTime? now}) async {
    recoveredFromCorruption = false;
    final utcNow = (now ?? DateTime.now()).toUtc();
    if (storage.localDataIdentity != identity) {
      recoveredFromCorruption = true;
      return [];
    }
    final unknown = await _readValue('$storageName.unknown');
    recoveredFromCorruption |= unknown != null;
    final pointer = await _readValue(storageName);
    final selected = pointer == '0' || pointer == '1'
        ? int.parse(pointer!)
        : null;
    final snapshots =
        <int, ({int revision, List<CostReservationJournalEntry> rows})>{};
    final order = selected == null ? [0, 1] : [selected, 1 - selected];
    for (final slot in order) {
      final value = await _readValue('$storageName.$slot');
      if (value == null) {
        if (slot == selected) recoveredFromCorruption = true;
        continue;
      }
      try {
        final rows = _decode(value);
        final decoded = jsonDecode(value) as Map<String, dynamic>;
        final revision = decoded['revision'] as int? ?? 0;
        snapshots[slot] = (revision: revision, rows: rows);
      } catch (error, stackTrace) {
        recoveredFromCorruption = true;
        AppLogger.instance.event(
          LogEvents.analyticsCostSettlementDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    final confirmed = snapshots[selected];
    if (confirmed != null) {
      _slot = selected;
      _revision = confirmed.revision;
    } else if (snapshots.isNotEmpty) {
      final newest = snapshots.entries.reduce(
        (a, b) => a.value.revision >= b.value.revision ? a : b,
      );
      // Legacy snapshots have no revision. Two such unpointed snapshots cannot
      // prove which holds were last confirmed, so retain a blocked recovery state.
      if (snapshots.length == 2 &&
          snapshots.values.first.revision == snapshots.values.last.revision) {
        recoveredFromCorruption = true;
      }
      _slot = newest.key;
      _revision = newest.value.revision;
    } else {
      recoveredFromCorruption |= pointer != null;
      _slot = null;
      _revision = 0;
    }
    final retainedRows =
        snapshots[_slot]?.rows ?? <CostReservationJournalEntry>[];
    try {
      // Save uncertainty before repairing: otherwise a later boot could mistake
      // the fallback for a complete account of all dispatched requests.
      if (recoveredFromCorruption) {
        final firstSeen = _firstSeenUnreadableAt(unknown) ?? utcNow;
        final marker = jsonEncode({
          'version': 1,
          'firstSeenUnreadableAt': firstSeen.toIso8601String(),
        });
        await storage.write('$storageName.unknown', marker);
        if (await storage.read('$storageName.unknown') != marker) {
          throw StateError('Cost journal uncertainty not confirmed');
        }
        if (!utcNow.isBefore(firstSeen.add(maxHoldAge))) {
          // The marker remains until both copies and the pointer are clean.
          // A crash or failed acknowledgement retries this cleanup while blocked.
          recoveredFromCorruption = false;
          // Preserve the selected known obligations, not an obsolete inactive
          // snapshot. The age bound removes only unquantified uncertainty.
          await replace(retainedRows);
          await replace(retainedRows);
          AppLogger.instance.event(
            LogEvents.analyticsCostUnknownExpiryObserved,
            fields: {'count': LogValue.count(1)},
          );
          await storage.delete('$storageName.unknown');
          if (await storage.read('$storageName.unknown') != null) {
            throw StateError('Cost journal uncertainty removal not confirmed');
          }
          return retainedRows;
        }
      }
      if (_slot != null && confirmed == null) {
        await storage.write(storageName, '$_slot');
        if (await storage.read(storageName) != '$_slot') {
          throw StateError('Cost journal repair not confirmed');
        }
      }
    } catch (error, stackTrace) {
      recoveredFromCorruption = true;
      AppLogger.instance.event(
        LogEvents.analyticsCostSettlementDegraded,
        error: error,
        stackTrace: stackTrace,
      );
    }
    return retainedRows;
  }

  DateTime? _firstSeenUnreadableAt(String? marker) {
    if (marker == null) return null;
    try {
      final decoded = jsonDecode(marker);
      if (decoded is! Map<String, dynamic> || decoded['version'] != 1) {
        return null;
      }
      final value = decoded['firstSeenUnreadableAt'];
      final date = value is String ? DateTime.tryParse(value) : null;
      return date != null && date.isUtc ? date : null;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.analyticsCostSettlementDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<String?> _readValue(String name) async {
    try {
      return await storage.read(name);
    } catch (error, stackTrace) {
      recoveredFromCorruption = true;
      AppLogger.instance.event(
        LogEvents.analyticsCostSettlementDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  List<CostReservationJournalEntry> _decode(String? value) {
    if (value == null || utf8.encode(value).length > maxBytes) {
      throw const FormatException('Cost journal unavailable');
    }
    final decoded = jsonDecode(value) as Map<String, dynamic>;
    if ((decoded['version'] != 1 && decoded['version'] != 2) ||
        decoded['identity'] != (identity.namespace ?? 'guest')) {
      throw const FormatException('Invalid cost journal version or identity');
    }
    if (decoded['version'] == 2) {
      final revision = decoded['revision'];
      final checksum = decoded.remove('checksum');
      if (revision is! int ||
          revision < 1 ||
          checksum !=
              sha256.convert(utf8.encode(jsonEncode(decoded))).toString()) {
        throw const FormatException('Invalid cost journal integrity');
      }
    }
    final rows = decoded['records'] as List<dynamic>;
    if (rows.length > maxRecords) {
      throw const FormatException('Cost journal too large');
    }
    final result = rows
        .map(
          (row) =>
              CostReservationJournalEntry.fromJson(row as Map<String, dynamic>),
        )
        .toList();
    if (result.map((row) => row.operationId).toSet().length != result.length) {
      throw const FormatException('Duplicate cost operation');
    }
    final generationIds = result
        .map((row) => row.generationId)
        .nonNulls
        .toList();
    if (generationIds.toSet().length != generationIds.length) {
      throw const FormatException('Duplicate cost generation');
    }
    return result;
  }

  /// Caller serializes replacements for this identity.
  Future<void> replace(List<CostReservationJournalEntry> records) async {
    if (recoveredFromCorruption) {
      throw StateError('Cost journal recovery incomplete');
    }
    if (records.map((row) => row.operationId).toSet().length !=
        records.length) {
      throw StateError('Duplicate cost operation');
    }
    if (records.length > maxRecords) {
      throw StateError('Cost journal full');
    }
    final snapshot = <String, Object?>{
      'version': 2,
      'revision': _revision + 1,
      'identity': identity.namespace ?? 'guest',
      'records': records.map((row) => row.toJson()).toList(),
    };
    final value = jsonEncode({
      ...snapshot,
      'checksum': sha256.convert(utf8.encode(jsonEncode(snapshot))).toString(),
    });
    if (utf8.encode(value).length > maxBytes) {
      throw StateError('Cost journal full');
    }
    final next = _slot == 0 ? 1 : 0;
    await storage.write('$storageName.$next', value);
    if (await storage.read('$storageName.$next') != value) {
      throw StateError('Cost journal write not confirmed');
    }
    await storage.write(storageName, '$next');
    if (await storage.read(storageName) != '$next') {
      throw StateError('Cost journal pointer not confirmed');
    }
    _slot = next;
    _revision++;
  }
}
