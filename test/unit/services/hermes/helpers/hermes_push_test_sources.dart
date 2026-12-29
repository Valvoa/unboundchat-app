// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';

final class RacingPushSource implements HermesPushTokenSource {
  final changes = StreamController<HermesPushToken?>.broadcast();
  final readEntered = Completer<void>();
  final _initial = Completer<HermesPushToken?>();

  void completeInitial(HermesPushToken? token) => _initial.complete(token);

  @override
  Future<HermesPushToken?> currentToken() {
    readEntered.complete();
    return _initial.future;
  }

  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

final class FailingPushSource implements HermesPushTokenSource {
  int readCalls = 0;
  final changes = StreamController<HermesPushToken?>.broadcast();

  @override
  Future<HermesPushToken?> currentToken() async {
    readCalls++;
    throw StateError('push source unavailable');
  }

  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

final class HangingPushSource implements HermesPushTokenSource {
  final changes = StreamController<HermesPushToken?>.broadcast();
  final pending = Completer<HermesPushToken?>();

  @override
  Future<HermesPushToken?> currentToken() => pending.future;

  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

final class SessionClientAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'test-bearer';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {}
}
