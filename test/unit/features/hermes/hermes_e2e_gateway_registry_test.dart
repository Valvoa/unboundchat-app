// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/store/hermes_e2e_gateway_registry.dart';

void main() {
  test(
    'replacement copies discovery input and reports only retired gateways',
    () {
      final registry = HermesE2eGatewayRegistry();
      final discovered = {'first', 'second'};
      expect(registry.replace(discovered), isEmpty);
      discovered.clear();
      expect(registry.ids, {'first', 'second'});

      // Store hooks read the registry at call time, including after replacement.
      Set<String> readIds() => registry.ids;
      expect(registry.replace({'second', 'third'}), {'first'});
      expect(readIds(), {'second', 'third'});
      expect(registry.replace({}), {'second', 'third'});
      expect(readIds(), isEmpty);
    },
  );
}
