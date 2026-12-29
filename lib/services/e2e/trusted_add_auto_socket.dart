// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/async/bounded.dart';
import '../logging/log_events.dart';
import 'protocol/protocol.dart';

/// A read socket has one outstanding request and no member authority.
abstract interface class AddAutoReadSocket {
  void send(Map<String, dynamic> frame);
  Future<Map<String, dynamic>> next();
  Future<void> close();
}

/// Ciphertext-only public transport: no login, headers or bootstrap secrets.
final class TrustedAddAutoSocket implements AddAutoReadSocket {
  TrustedAddAutoSocket._(this.socket)
    : reader = StreamIterator<dynamic>(socket);
  final WebSocket socket;
  final StreamIterator<dynamic> reader;
  static Future<AddAutoReadSocket> connect(Uri uri) async {
    if (uri.scheme != 'wss' || uri.userInfo.isNotEmpty || uri.hasFragment) {
      protocolFail('invalid_shape');
    }
    final pending = WebSocket.connect(uri.toString());
    var retired = false;
    // An upgrade completing after the deadline must release its remote slot.
    final connected = pending.then((socket) async {
      if (retired) {
        await socket.close();
        throw TimeoutException('delivery_unknown');
      }
      return socket;
    });
    try {
      return TrustedAddAutoSocket._(
        await bounded(
          connected,
          within: const Duration(seconds: 5),
          onTimeout: LogEvents.addAutoTicketTimedOut,
        ),
      );
    } finally {
      retired = true;
    }
  }

  @override
  void send(Map<String, dynamic> frame) => socket.add(canonicalString(frame));
  @override
  Future<Map<String, dynamic>> next() async {
    if (!await reader.moveNext()) {
      throw const SocketException('delivery_unknown');
    }
    final raw = reader.current;
    if (raw is! String) protocolFail('invalid_encoding');
    return protocolMap(parseCanonical(utf8.encode(raw), maxBytes: 270000));
  }

  @override
  Future<void> close() async {
    await reader.cancel();
    await socket.close();
  }
}
