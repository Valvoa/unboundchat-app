// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _DiscoveryHttp implements HttpClientAdapter {
  final paths = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    paths.add(options.uri.path);
    return options.uri.path.endsWith('/availability')
        ? ResponseBody.fromString('{"enabled":true}', 200)
        : ResponseBody.fromString('{"error":"pair_used"}', 409);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'joiner discovers directly and preserves refusal classification',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final http = _DiscoveryHttp(), logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final origin = Uri.parse('https://mail.test');
      final relay = TrustedAddAutoRelay(
        origin: origin,
        enabled: true,
        dio: Dio()..httpClientAdapter = http,
      );
      addTearDown(relay.close);
      final container = ProviderContainer(
        overrides: [
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          trustedAddAutoRelayProvider.overrideWith((ref, origin) => relay),
        ],
      );
      addTearDown(container.dispose);
      final vectors =
          jsonDecode(
                File(
                  'protocol/vectors/trusted-add-auto-v1-r7.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final controller = container.read(
        addCodeControllerProvider(null).notifier,
      );
      await controller.actions.submit(vectors['code'] as String);
      expect(http.paths, ['/e2e/v7/add-auto/fetch']);
      expect(controller.view.phase, AddCodePhase.unavailable);
      expect(controller.view.isTerminal, isTrue);
      expect(controller.view.outcome, AddCodeOutcome.refused);
      expect(logs.join(), contains('event=add_auto.discover.degraded'));
      expect(logs.join(), contains('errorCode=pair_used'));
    },
  );
}
