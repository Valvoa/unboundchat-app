// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unbound_platform/unbound_platform.dart';

class FakeGoogleSignInPort
    implements GoogleSignInPort, GoogleAuthorizationClient {
  @override
  bool supported = true;
  bool interactive = true;
  final calls = <String>[];
  final hints = <List<String>>[];
  final headerRequests = <({List<String> scopes, bool prompt})>[];
  final headerQueue = <Map<String, String>?>[];
  final cleared = <String>[];
  final events = StreamController<GoogleAuthenticationEvent>.broadcast();
  late GoogleAccount account = FakeGoogleAccount(this);
  Future<GoogleAccount>? authenticateReply;
  Future<GoogleAccount?>? restoreReply;
  Future<Map<String, String>?>? headersReply;
  Map<String, String>? headers = const {'Authorization': 'Bearer synthetic'};
  Map<String, dynamic>? passiveReply;
  Future<void>? initializeReply;
  Future<void>? disconnectReply;
  String? clientId;
  String? serverClientId;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    calls.add('initialize');
    this.clientId = clientId;
    this.serverClientId = serverClientId;
    await initializeReply;
  }

  @override
  bool supportsAuthenticate() {
    calls.add('supportsAuthenticate');
    return interactive;
  }

  @override
  Future<GoogleAccount> authenticate({
    List<String> scopeHint = const [],
  }) async {
    calls.add('authenticate');
    hints.add(List.of(scopeHint));
    return authenticateReply ?? account;
  }

  @override
  Future<GoogleAccount?>? attemptLightweightAuthentication() {
    calls.add('restore');
    return restoreReply;
  }

  @override
  Stream<GoogleAuthenticationEvent> get authenticationEvents => events.stream;

  @override
  GoogleAuthorizationClient get authorizationClient => this;

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
  }) async {
    calls.add('headers');
    headerRequests.add((scopes: List.of(scopes), prompt: promptIfNecessary));
    return headerQueue.isNotEmpty
        ? headerQueue.removeAt(0)
        : headersReply ?? headers;
  }

  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async {
    calls.add('clear');
    cleared.add(accessToken);
  }

  @override
  Future<Map<String, dynamic>?> authorizeWithoutResolution(
    List<String> scopes,
  ) async {
    calls.add('passiveAndroid');
    return passiveReply;
  }

  @override
  Future<void> disconnect() async {
    calls.add('disconnect');
    await disconnectReply;
  }
}

class FakeGoogleAccount implements GoogleAccount {
  FakeGoogleAccount(
    this.authorizationClient, {
    this.id = 'account-a',
    this.email = 'a@example.test',
    this.idToken = 'synthetic-id-token',
  });
  @override
  final String id;
  @override
  final String email;
  @override
  final String? idToken;
  @override
  final GoogleAuthorizationClient authorizationClient;
  @override
  String? get displayName => 'Synthetic account';
  @override
  String? get photoUrl => null;
}
