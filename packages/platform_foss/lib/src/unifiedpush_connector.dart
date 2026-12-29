// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';

/// Registration-only bridge to unifiedpush_android 3.5.0's native plugin.
///
/// Keep the facade loadable in Play's SDK-free adapter contract tests. Importing
/// the federated Dart library here would require its packages in the Play graph.
/// The FOSS manifest alone installs the upstream plugin; native PushService owns
/// decryption/reception and never starts the Flutter background entry point.
abstract final class UnifiedPushConnector {
  static const _channel = MethodChannel(
    'org.unifiedpush.flutter.connector.PLUGIN_CHANNEL',
  );

  static Future<String?> getDistributor() =>
      _channel.invokeMethod<String>('getDistributor');

  static Future<List<String>> getDistributors() async =>
      await _channel.invokeListMethod<String>('getDistributors', [
        <String>[],
      ]) ??
      const [];

  static Future<void> saveDistributor(String distributor) =>
      _channel.invokeMethod<void>('saveDistributor', [distributor]);

  static Future<void> register({required String instance}) =>
      // The upstream register(named args) API uses this native wire name.
      _channel.invokeMethod<void>('registerApp', [
        instance,
        <String>[],
        null,
        null,
      ]);

  static Future<void> unregister(String instance) =>
      _channel.invokeMethod<void>('unregister', [instance]);
}
