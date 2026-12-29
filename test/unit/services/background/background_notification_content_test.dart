// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('completion cannot replace the foreground service notice', () async {
    final lifecycle = _Lifecycle();
    when(() => lifecycle.isInBackground).thenReturn(true);
    final identities = <(int, String?)>[];
    final service = BackgroundStreamingService(
      lifecycle: lifecycle,
      isAndroid: false,
      notificationInitializer: () async {},
      notificationSink: (id, title, body, payload, details) async {
        identities.add((id, details.android!.tag));
      },
    );
    await service.initialize();
    for (final conversationId in <int?>[null, 1, 999, 1000, 1001]) {
      final lease = await service.acquireStreamingLease(
        key: 'chat:$conversationId',
        conversationId: conversationId,
      );
      await lease.release(showCompletionNotification: true);
    }
    expect(identities, hasLength(5));
    // Android identifies a notification by both ID and tag. The foreground
    // plugin defaults to ID 1000 with no tag.
    expect(identities, isNot(contains((1000, null))));
    expect(identities.map((identity) => identity.$2), everyElement(isNotNull));
  });
  test(
    'completion replaces by chat, carries a tap, and honors privacy',
    () async {
      final notices =
          <({int id, String title, String body, String? payload})>[];
      var visibility = NotificationContentVisibility.showContent;
      final lifecycle = _Lifecycle();
      when(() => lifecycle.isInBackground).thenReturn(true);
      final service = BackgroundStreamingService(
        lifecycle: lifecycle,
        isAndroid: false,
        notificationInitializer: () async {},
        contentVisibility: () => visibility,
        notificationSink: (id, title, body, payload, details) async {
          notices.add((id: id, title: title, body: body, payload: payload));
          expect(details.android!.channelName, 'AI Response Complete');
        },
      );
      await service.initialize();
      for (var i = 0; i < 2; i++) {
        final lease = await service.acquireStreamingLease(
          key: 'chat:42',
          conversationId: 42,
        );
        await lease.release(
          showCompletionNotification: true,
          conversationTitle: 'Private chat',
        );
        if (i == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1100));
        }
      }
      expect(notices, hasLength(2));
      expect(notices[0].id, notices[1].id);
      expect(notices[0].payload, 'chat:42');
      expect(
        BackgroundStreamingService.conversationIdFromPayload(
          notices[0].payload,
        ),
        42,
      );
      expect(notices[0].body, contains('Private chat'));
      visibility = NotificationContentVisibility.anonymous;
      final lease = await service.acquireStreamingLease(
        key: 'chat:42',
        conversationId: 42,
      );
      await lease.release(
        showCompletionNotification: true,
        conversationTitle: 'Private chat',
      );
      expect(notices.last.title, 'New activity');
      expect(notices.last.body, 'Open UnboundChat to see it.');
      expect(
        '${notices.last.title} ${notices.last.body}',
        isNot(contains('Private chat')),
      );
      final fallback = await service.acquireStreamingLease(key: 'no-chat');
      await fallback.release(
        showCompletionNotification: true,
        wasSuccessful: false,
      );
      expect(notices.last.id, 0);
      expect(notices.last.payload, isNull);
      expect(notices.last.title, 'New activity');
      expect(notices.last.body, 'Open UnboundChat to see it.');
    },
  );
}
