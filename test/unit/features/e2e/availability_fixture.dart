// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/e2e/add_code_relay.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

final class AvailabilityFixture {
  AvailabilityFixture() {
    final dio = Dio()..httpClientAdapter = _Discovery(this);
    relay = AddCodeRelay(origin: origin, dio: dio);
    container = ProviderContainer(
      overrides: [
        hermesRelayBaseUriProvider.overrideWithValue(origin),
        hermesE2eGatewaysProvider.overrideWith(
          (_) async => {
            'a': {'url': 'wss://availability.example/e2e/v1'},
            'b': {'url': 'wss://availability.example/e2e/v1'},
          },
        ),
        addCodeRelayProvider(origin).overrideWithValue(relay),
        addCodeGatewayGenerationProvider.overrideWith(
          (ref, binding) => generation,
        ),
        addCodeConnectorCapabilitiesProvider.overrideWith((ref, binding) {
          ref.watch(addCodeGatewayGenerationProvider(binding));
          negotiations++;
          return pending?.future ?? Future.value(capabilities);
        }),
      ],
    );
  }
  static final origin = Uri.parse('https://availability.example');
  late final ProviderContainer container;
  late final AddCodeRelay relay;
  Object? generation = Object();
  int discoveries = 0, negotiations = 0;
  bool enabled = true;
  Set<String> capabilities = {addCodeCapability};
  Completer<Set<String>>? pending;
  Completer<void>? discoveryPending;

  Future<bool> read([String binding = 'a']) =>
      container.read(addCodeAvailabilityProvider(binding).future);

  void refresh({bool authorityChanged = false}) {
    // Invoke the production retry path through a live Ref, just as Devices does.
    final action = Provider<void>(
      (ref) => refreshAddCodeAvailability(
        ref,
        'a',
        authorityChanged: authorityChanged,
      ),
    );
    container.read(action);
    container.invalidate(action);
  }

  void changeGeneration() {
    generation = Object();
    container.invalidate(addCodeGatewayGenerationProvider('a'));
  }

  void dispose() {
    container.dispose();
    relay.close();
  }
}

final class _Discovery implements HttpClientAdapter {
  _Discovery(this.fixture);
  final AvailabilityFixture fixture;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fixture.discoveries++;
    await fixture.discoveryPending?.future;
    return ResponseBody.fromString('{"enabled":${fixture.enabled}}', 200);
  }

  @override
  void close({bool force = false}) {}
}
