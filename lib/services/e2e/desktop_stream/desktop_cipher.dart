// SPDX-License-Identifier: MIT
part of 'desktop_protocol.dart';

/// One volatile cipher per admitted setup. Cannot reset counters or reopen.
final class DesktopCipher {
  DesktopCipher._(this.setup, this._tx, this._rx);
  final DesktopSetup setup;
  final DesktopKeys _tx, _rx;
  int _send = 1, _receive = 1;
  bool _closed = false, _sending = false, _receiving = false;

  static Future<DesktopCipher> create(DesktopSetup setup, List<int> key) async {
    final tx = await DesktopKeys.derive(key, setup.body, 'phone_to_connector');
    try {
      final rx = await DesktopKeys.derive(
        key,
        setup.body,
        'connector_to_phone',
      );
      return DesktopCipher._(setup, tx, rx);
    } catch (error) {
      tx.destroy();
      rethrow;
    }
  }

  void _check(DesktopContext Function() current) {
    if (_closed) protocolFail('stream_closed');
    setup.check(current());
  }

  Future<List<int>> seal(
    List<int> plain,
    DesktopContext Function() current, {
    bool close = false,
  }) async {
    _check(current);
    if (_sending) protocolFail('stream_busy');
    if (_send >= _safeInteger) protocolFail('sequence_exhausted');
    if (plain.length > desktopChunkLimit || close && plain.isNotEmpty) {
      protocolFail('limit_exceeded');
    }
    _sending = true;
    try {
      final header = <String, dynamic>{
        'v': 1,
        'stream_id': setup.streamId,
        'direction': 'phone_to_connector',
        'sequence': _send,
        'type': close ? 'close' : 'rfb',
        'length': plain.length,
      };
      final ct = await aesSeal(
        _tx.key,
        hpkeNonce(_tx.nonce, BigInt.from(_send)),
        [...desktopDomain('frame'), ...canonical(header)],
        plain,
      );
      _check(current);
      _send++;
      if (close) destroy();
      return canonical({'header': header, 'ciphertext': hex(ct)});
    } finally {
      _sending = false;
    }
  }

  Future<List<int>> open(
    List<int> encoded,
    DesktopContext Function() current,
  ) async {
    _check(current);
    if (_receiving) protocolFail('stream_busy');
    final f = protocolMap(parseCanonical(encoded, maxBytes: 132000));
    exact(f, ['header', 'ciphertext']);
    final h = protocolMap(f['header']);
    exact(h, ['v', 'stream_id', 'direction', 'sequence', 'type', 'length']);
    requireInteger(h['sequence'], 1);
    requireInteger(h['length']);
    requireHex(h['stream_id'], 16);
    if (h['v'] != 1) protocolFail('unsupported_version');
    if (h['stream_id'] != setup.streamId) protocolFail('wrong_stream');
    if (h['direction'] != 'connector_to_phone') protocolFail('wrong_direction');
    final length = h['length'] as int, seq = h['sequence'] as int;
    if (!['rfb', 'close'].contains(h['type']) ||
        length > desktopChunkLimit ||
        h['type'] == 'close' && length != 0) {
      protocolFail('limit_exceeded');
    }
    requireHex(f['ciphertext'], length + 16);
    if (seq < _receive) protocolFail('replay_rejected');
    if (seq != _receive) protocolFail('sequence_gap');
    if (seq >= _safeInteger) protocolFail('sequence_exhausted');
    _receiving = true;
    try {
      late final List<int> plain;
      try {
        plain = await aesOpen(
          _rx.key,
          hpkeNonce(_rx.nonce, BigInt.from(seq)),
          [...desktopDomain('frame'), ...canonical(h)],
          unhex(f['ciphertext'] as String),
        );
      } catch (error) {
        throw const FormatException('invalid_frame');
      }
      try {
        _check(current);
      } catch (error) {
        plain.fillRange(0, plain.length, 0);
        rethrow;
      }
      _receive++;
      if (h['type'] == 'close') destroy();
      return plain;
    } finally {
      _receiving = false;
    }
  }

  bool get closed => _closed;
  void destroy() {
    _closed = true;
    _tx.destroy();
    _rx.destroy();
  }
}
