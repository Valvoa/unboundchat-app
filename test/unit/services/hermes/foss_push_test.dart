// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_api/platform_api.dart';

// The twin implementation packages share a name, so this contract uses a path.
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/src/push.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const connector = MethodChannel(
    'org.unifiedpush.flutter.connector.PLUGIN_CHANNEL',
  );
  const methods = MethodChannel('com.marko.unboundchat/hermes_fcm/methods');
  final calls = <String>[];
  var choices = <String>[];
  String? saved;
  String? pendingDeparture;
  Object? credential;
  Future<Object?> Function(MethodCall)? connectorOverride;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    choices = [];
    saved = null;
    pendingDeparture = null;
    credential = null;
    connectorOverride = null;
    messenger.setMockMethodCallHandler(connector, (call) async {
      calls.add(call.method);
      final override = connectorOverride;
      if (override != null) return override(call);
      return switch (call.method) {
        'getDistributor' => saved,
        'getDistributors' => choices,
        'saveDistributor' => saved = (call.arguments as List).first as String,
        'registerApp' => null,
        'unregister' => null,
        _ => throw StateError('Unknown connector call'),
      };
    });
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'pendingPushDeparture' => pendingDeparture,
        'finishPushDeparture' => pendingDeparture = null,
        'pushInstance' => 'current-instance',
        'departPush' => 'old-instance',
        'currentPushRegistration' => credential,
        'choosePushDistributor' => choices.last,
        'showPushUnavailable' => true,
        _ => throw StateError('Unknown native call'),
      };
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(connector, null);
    messenger.setMockMethodCallHandler(methods, null);
  });
  test('no distributor gives visible setup guidance once', () async {
    final push = FossPush()..setUnavailableMessage('Localized setup guidance');
    expect((await push.current()).status, PlatformStatus.unavailable);
    await push.current();
    expect(calls.where((c) => c == 'showPushUnavailable'), hasLength(1));
    expect(calls, isNot(contains('registerApp')));
  });
  test('one distributor is selected without asking', () async {
    choices = ['org.distributor.one'];
    credential = 'opaque-private-credential';
    final result = await FossPush().current();
    expect(saved, choices.single);
    expect(calls, isNot(contains('choosePushDistributor')));
    expect(calls, contains('registerApp'));
    expect(result.value?.provider, PushProvider.unifiedPush);
    expect(result.value?.credential, credential);
  });
  test('multiple distributors ask before saving one', () async {
    choices = ['org.distributor.one', 'org.distributor.two'];
    await FossPush().current();
    expect(
      calls.indexOf('choosePushDistributor'),
      lessThan(calls.indexOf('saveDistributor')),
    );
    expect(saved, choices.last);
  });
  test('a restart finishes saved unregister work before registering', () async {
    pendingDeparture = 'crash-interrupted-instance';
    choices = ['org.distributor.one'];
    await FossPush().current();
    expect(pendingDeparture, isNull);
    expect(
      calls.indexOf('unregister'),
      lessThan(calls.indexOf('getDistributor')),
    );
    expect(
      calls.indexOf('finishPushDeparture'),
      lessThan(calls.indexOf('pushInstance')),
    );
  });
  test(
    'departure fences an in-flight read before a new instance can exist',
    () async {
      final waiting = Completer<Object?>();
      connectorOverride = (call) =>
          call.method == 'getDistributor' ? waiting.future : Future.value(null);
      final push = FossPush();
      final reading = push.current();
      final departure = push.disconnect();
      waiting.complete('org.distributor.one');
      expect((await reading).status, PlatformStatus.cancelled);
      await departure;
      expect(calls, isNot(contains('pushInstance')));
      expect(
        calls.indexOf('departPush'),
        lessThan(calls.indexOf('unregister')),
      );
    },
  );
}
