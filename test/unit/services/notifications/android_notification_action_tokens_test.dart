// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_run_notification_ids.dart';
import 'package:unboundchat/services/notifications/android_notification_action_tokens.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/streaming_engine');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'native invalidation must confirm the exact notification slot',
    () async {
      final id = agentRunAttentionNotificationId('run');
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'invalidateNotificationActions');
        expect(call.arguments, {'id': id});
        return true;
      });
      expect(await prepareAgentPermissionNotificationActions(id), isTrue);
    },
  );

  test(
    'an old native build without the method keeps actions disabled',
    () async {
      expect(
        await prepareAgentPermissionNotificationActions(
          agentRunAttentionNotificationId('run'),
        ),
        isFalse,
      );
    },
  );

  test('a native failure keeps actions disabled', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (_) async =>
          throw PlatformException(code: 'notification_actions_unavailable'),
    );
    expect(
      await prepareAgentPermissionNotificationActions(
        agentRunAttentionNotificationId('run'),
      ),
      isFalse,
    );
  });
}
