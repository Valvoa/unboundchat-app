// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/data/secure_byoc_token_store.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const canary = 'private-byoc-token-do-not-log';
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('token is memory only until remember is ticked; never logged', () async {
    final fixture = SetupFixture();
    final storage = SecureStorageService();
    final tokens = SecureByocTokenStore(storage);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    ByocSetupController make() => ByocSetupController(
      store: fixture.store,
      clients: {CloudChoice.hetzner: fixture.cloud},
      tokens: tokens,
      reachability: fixture.reachability,
      bootstrap: (plan, limit) async => '#cloud-config',
    );
    final first = make();
    await first.initialize();
    first.choose(CloudChoice.hetzner);
    await first.validateToken(canary, remember: false);
    await chooseFixtureModel(first);
    expect(first.stage, SetupStage.plan);
    expect(await tokens.read(CloudChoice.hetzner), isNull);
    first.dispose();
    final next = make();
    await next.initialize();
    next.choose(CloudChoice.hetzner);
    await next.validateToken(canary, remember: true);
    await chooseFixtureModel(next);
    expect(await tokens.read(CloudChoice.hetzner), canary);
    next.back();
    next.choose(CloudChoice.hetzner);
    await next.validateToken(canary, remember: false);
    await chooseFixtureModel(next);
    expect(await tokens.read(CloudChoice.hetzner), isNull);
    expect(await storage.exportAllApiKeys(), isEmpty);
    expect(lines.join(), isNot(contains(canary)));
    next.dispose();
  });

  test('opting out removes a saved token even when validation fails', () async {
    final fixture = SetupFixture();
    fixture.tokens.values[CloudChoice.hetzner] = 'old-saved-token';
    fixture.cloud.failure = const ByocException(ByocFailure.invalidToken);
    final controller = fixture.controller();
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('invalid-token', remember: false);
    await chooseFixtureModel(controller);
    expect(controller.failure, SetupProblem.invalidToken);
    expect(await fixture.tokens.read(CloudChoice.hetzner), isNull);
    expect(fixture.cloud.serverCreates, 0);
    controller.dispose();
  });

  test('storage exceptions stay private and block progress', () async {
    final fixture = SetupFixture();
    final tokens = _UnavailableTokens();
    final controller = ByocSetupController(
      store: fixture.store,
      clients: {CloudChoice.hetzner: fixture.cloud},
      tokens: tokens,
      reachability: fixture.reachability,
      bootstrap: (plan, limit) async => '#cloud-config',
    );
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken(canary, remember: true);
    await chooseFixtureModel(controller);
    expect(controller.failure, SetupProblem.storage);
    expect(controller.stage, SetupStage.token);
    expect(fixture.cloud.serverCreates, 0);
    expect(lines.join(), isNot(contains(canary)));
    controller.dispose();
  });
}

class _UnavailableTokens implements ByocTokenStore {
  @override
  Future<String?> read(CloudChoice provider) async => null;
  @override
  Future<void> save(CloudChoice provider, String token) async =>
      throw PlatformException(code: 'storage_failed', message: token);
  @override
  Future<void> delete(CloudChoice provider) async =>
      throw StateError('unavailable');
}
