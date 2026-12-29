// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:unboundchat/services/logging/socket_fault.dart';

void main() {
  test('socket faults have fixed tags, never messages or addresses', () {
    final cases = <(Object, SocketFaultKind)>[
      (
        const SocketException('Failed host lookup: PRIVATE'),
        SocketFaultKind.dns,
      ),
      (
        const SocketException('PRIVATE', osError: OSError('PRIVATE', 111)),
        SocketFaultKind.refused,
      ),
      (TimeoutException('PRIVATE'), SocketFaultKind.timeout),
      (
        const SocketException('PRIVATE', osError: OSError('PRIVATE', 104)),
        SocketFaultKind.reset,
      ),
      (const HandshakeException('PRIVATE'), SocketFaultKind.tls),
      (StateError('PRIVATE'), SocketFaultKind.other),
    ];
    for (final (error, tag) in cases) {
      expect(socketFaultKind(error), tag);
      expect(
        socketFaultKind(
          DioException(requestOptions: RequestOptions(), error: error),
        ),
        tag,
      );
    }
  });

  test('only known DNS and lost routes become an offline state', () {
    expect(
      isKnownNetworkLoss(ClientException('Failed host lookup: PRIVATE')),
      isTrue,
    );
    expect(
      isKnownNetworkLoss(
        const SocketException('PRIVATE', osError: OSError('PRIVATE', 113)),
      ),
      isTrue,
    );
    expect(
      isKnownNetworkLoss(const SocketException('Connection refused')),
      isFalse,
    );
    expect(isKnownNetworkLoss(const HandshakeException('PRIVATE')), isFalse);
  });
}
