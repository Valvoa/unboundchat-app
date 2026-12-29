// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'protocol.dart';
import '../../../core/errors/exceptions.dart';
import '../../logging/log_fields.dart';

/// Durable receipt index for one binding and sender. Keep IDs across epochs.
final class ReplayState {
  ReplayState({required this.epoch});

  factory ReplayState.fromJson(
    Map<String, dynamic> json, {
    ReplayState? previous,
  }) {
    // The owner may reuse only an exact committed snapshot. A failed or
    // uncertain transaction, another writer, or rotation forces a reload.
    if (previous != null &&
        previous._ids.isEmpty &&
        !json.containsKey('ids') &&
        json['idsPacked'] is String &&
        previous._packedEncoding == json['idsPacked'] &&
        previous.epoch == json['epoch'] &&
        previous.through == json['through'] &&
        previous.lastId == json['lastId'] &&
        previous.lastHash == json['lastHash']) {
      return previous;
    }
    final result = ReplayState(epoch: json['epoch'] as int)
      ..through = json['through'] as int
      ..lastId = json['lastId'] as String
      ..lastHash = json['lastHash'] as String;
    for (final row in json['ids'] as List? ?? []) {
      result._ids[row['id'] as String] = Map<String, dynamic>.from(row);
    }
    // Lossless lifetime tombstones: ID, epoch, sequence and envelope hash.
    // A window alone would admit an old ID at a new sequence after rotation.
    if (json['idsPacked'] case final String packed) {
      final bytes = base64Decode(packed);
      if (bytes.length % 64 != 0) protocolFail('recovery_blocked');
      final data = ByteData.sublistView(bytes);
      for (var i = 0; i < bytes.length; i += 64) {
        _readCounter(data, i + 16);
        _readCounter(data, i + 24);
      }
      if (result._ids.isEmpty) {
        result._packed = bytes;
        result._packedEncoding = packed;
      } else {
        // Migrate mixed legacy records once, preserving packed precedence.
        for (final row in _unpack(bytes)) {
          result._ids[row['id'] as String] = row;
        }
      }
    }
    return result;
  }

  final int epoch;
  int through = 0;
  String lastId = '', lastHash = '';
  final _ids = <String, Map<String, dynamic>>{};
  // Historical bytes are immutable and already validated. Re-encoding their
  // hex IDs/hashes per envelope made catch-up scale with lifetime traffic.
  Uint8List _packed = Uint8List(0);
  String? _packedEncoding;
  Map<String, int>? _packedOffsets;

  static Iterable<Map<String, dynamic>> _unpack(Uint8List bytes) sync* {
    final data = ByteData.sublistView(bytes);
    for (var i = 0; i < bytes.length; i += 64) {
      yield {
        'id': hex(Uint8List.sublistView(bytes, i, i + 16)),
        'epoch': _readCounter(data, i + 16),
        'seq': _readCounter(data, i + 24),
        'hash': hex(Uint8List.sublistView(bytes, i + 32, i + 64)),
      };
    }
  }

  Map<String, dynamic>? _packedReceipt(String id) {
    // Build once for immutable history, then extend when pending IDs pack.
    // Offsets retain the original lifetime epoch/sequence/hash receipt bytes.
    final offsets = _packedOffsets ??= {
      for (var i = 0; i < _packed.length; i += 64)
        hex(Uint8List.sublistView(_packed, i, i + 16)): i,
    };
    final offset = offsets[id];
    if (offset == null) return null;
    final data = ByteData.sublistView(_packed);
    return {
      'id': id,
      'epoch': _readCounter(data, offset + 16),
      'seq': _readCounter(data, offset + 24),
      'hash': hex(Uint8List.sublistView(_packed, offset + 32, offset + 64)),
    };
  }

  // ByteData's Uint64 accessors throw on Dart's JavaScript targets. Two words
  // preserve every protocol-safe integer without 32-bit JavaScript shifts.
  static int _readCounter(ByteData data, int offset) {
    final value =
        data.getUint32(offset) * 0x100000000 + data.getUint32(offset + 4);
    requireInteger(value, 1);
    return value;
  }

  static void _writeCounter(ByteData data, int offset, int value) {
    requireInteger(value, 1);
    data.setUint32(offset, value ~/ 0x100000000);
    data.setUint32(offset + 4, value % 0x100000000);
  }

  /// Accepts authenticated envelope hashes only, before any visible work.
  String accept(int epoch, int seq, String id, String hash) {
    requireInteger(seq, 1);
    requireHex(id, 16);
    requireHex(hash, 32);
    if (epoch != this.epoch) protocolFail('stale_epoch');
    if (seq == through && id == lastId) {
      if (hash != lastHash) protocolFail('idempotency_conflict');
      return 'duplicate';
    }
    final old = _ids[id] ?? _packedReceipt(id);
    if (old != null &&
        (old['epoch'] != epoch || old['seq'] != seq || old['hash'] != hash)) {
      protocolFail('idempotency_conflict');
    }
    if (seq <= through) protocolFail('replay_rejected');
    if (seq != through + 1) protocolFail('sequence_gap');
    if (old == null) {
      _ids[id] = {'id': id, 'epoch': epoch, 'seq': seq, 'hash': hash};
    }
    through = seq;
    lastId = id;
    lastHash = hash;
    return 'new';
  }

  /// Requires a separately verified list transition; never clears lifetime IDs.
  ReplayState rotated(int nextEpoch) {
    if (nextEpoch != epoch + 1) protocolFail('list_rollback');
    final next = ReplayState(epoch: nextEpoch)
      .._packed = _packed
      .._packedEncoding = _packedEncoding
      .._packedOffsets = _packedOffsets == null
          ? null
          : Map<String, int>.of(_packedOffsets!);
    next._ids.addAll(_ids);
    return next;
  }

  /// Legacy receipt maps remain available for public conformance fixtures.
  Map<String, dynamic> toJson({bool compact = true}) {
    if (!compact) {
      return {
        'epoch': epoch,
        'through': through,
        'lastId': lastId,
        'lastHash': lastHash,
        'ids': {
          for (final row in _unpack(_packed)) row['id'] as String: row,
          ..._ids,
        }.values.toList(),
      };
    }
    if (_ids.isNotEmpty) {
      final bytes = Uint8List(_packed.length + _ids.length * 64)
        ..setRange(0, _packed.length, _packed);
      final data = ByteData.sublistView(bytes);
      var offset = _packed.length;
      for (final row in _ids.values) {
        _packedOffsets?[row['id'] as String] = offset;
        bytes.setRange(offset, offset + 16, unhex(row['id'] as String));
        _writeCounter(data, offset + 16, row['epoch'] as int);
        _writeCounter(data, offset + 24, row['seq'] as int);
        bytes.setRange(offset + 32, offset + 64, unhex(row['hash'] as String));
        offset += 64;
      }
      _packed = bytes;
      _packedEncoding = null;
      _ids.clear();
    }
    return {
      'epoch': epoch,
      'through': through,
      'lastId': lastId,
      'lastHash': lastHash,
      'idsPacked': _packedEncoding ??= base64Encode(_packed),
    };
  }
}

/// Per-recipient acknowledgements for an exact persisted sender outbox.
final class DeliveryState {
  DeliveryState(
    this.epoch,
    this.sender,
    this.outbox, {
    Map<String, int>? acked,
    Map<String, dynamic>? receipts,
  }) : acked = acked ?? {},
       receipts = receipts ?? {};
  final int epoch;
  final String sender;
  final List<Map<String, dynamic>> outbox;
  final Map<String, int> acked;
  final Map<String, dynamic> receipts;

  void accept(String recipient, Map<String, dynamic> ack) {
    exact(ack, [
      'kind',
      'epoch',
      'sender',
      'through',
      'envelope_id',
      'envelope_hash',
    ]);
    requireInteger(ack['through'], 1);
    final through = ack['through'] as int;
    if (ack['kind'] != 'delivery_ack') {
      throw const DeliveryCheckFailure('replay_rejected', 'kind_mismatch');
    }
    if (ack['epoch'] != epoch) {
      throw const DeliveryCheckFailure('replay_rejected', 'epoch_mismatch');
    }
    if (ack['sender'] != sender) {
      throw const DeliveryCheckFailure('replay_rejected', 'sender_mismatch');
    }
    if (through < (acked[recipient] ?? 0)) {
      throw const DeliveryCheckFailure('replay_rejected', 'decreasing_receipt');
    }
    final rows = outbox.where((row) => row['seq'] == through);
    final previous = receipts[recipient];
    if (rows.isEmpty && through == acked[recipient] && previous != null) {
      if (previous['through'] != through ||
          previous['envelope_id'] != ack['envelope_id'] ||
          previous['envelope_hash'] != ack['envelope_hash']) {
        throw const DeliveryCheckFailure('invalid_shape', 'receipt_mismatch');
      }
      return;
    }
    if (rows.length != 1) {
      throw DeliveryCheckFailure(
        'invalid_shape',
        rows.isEmpty ? 'no_matching_outbound' : 'ambiguous_outbound',
      );
    }
    final row = rows.single;
    if (row['id'] != ack['envelope_id']) {
      throw const DeliveryCheckFailure('invalid_shape', 'id_mismatch');
    }
    if (row['hash'] != ack['envelope_hash']) {
      throw const DeliveryCheckFailure('invalid_shape', 'hash_mismatch');
    }
    if (!(row['recipients'] as List).contains(recipient)) {
      throw const DeliveryCheckFailure('invalid_shape', 'recipient_mismatch');
    }
    acked[recipient] = through;
    receipts[recipient] = {
      'through': through,
      'envelope_id': ack['envelope_id'],
      'envelope_hash': ack['envelope_hash'],
    };
  }
}

/// Same protocol verdict, with only the fixed invariant name added for export.
final class DeliveryCheckFailure extends FormatException with LoggableError {
  const DeliveryCheckFailure(super.message, this.subcheck);
  final String subcheck;
  @override
  String get errorCode => AppErrorCode.asyncReadFailed;
  @override
  Map<String, LogValue> get fields => {'subcheck': LogValue.token(subcheck)};
}
