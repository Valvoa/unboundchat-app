// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/desktop/hermes_desktop_notifications.dart';
import 'package:unboundchat/services/hermes/desktop/hermes_desktop_reply_source.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';

import '../../../../helpers/hermes_runtime_fixture.dart';
import '../../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('desktop hidden and inactive keep Simple; Android paused parks', () {
    // The lifecycle rule is platform independent. Desktop embedders send
    // hidden/inactive; Android sends paused when the activity goes to sleep.
    expect(hermesLiveSuspendedFor(AppLifecycleState.hidden), isFalse);
    expect(hermesLiveSuspendedFor(AppLifecycleState.inactive), isFalse);
    expect(hermesLiveSuspendedFor(AppLifecycleState.paused), isTrue);
  });

  test(
    'unfocused real answer shows; next answer replaces the chat slot',
    () async {
      final h = _Harness();
      await h.start();
      await h.emit(1);
      await h.emit(2);
      expect(h.shown, hasLength(2));
      expect(h.shown[0].id, h.shown[1].id);
      expect(h.shown.last.payload, 'chat:7:12');
      expect(h.logs.join(), contains('operation=shown'));
      expect(h.logs.join(), contains('operation=replaced'));
    },
  );

  test(
    'multipart answer across catch-up pages alerts with its start once',
    () async {
      final packets = _connectorMultipartPackets();
      final shown = await _desktopAlertsFromCatchUp(packets);
      final start = (packets.first['body']['content'] as String)
          .split(' ')
          .take(4)
          .join(' ');
      expect(shown.map((alert) => alert.body), [
        startsWith(start),
        'Later independent reply.',
      ]);
    },
  );

  test(
    'late multipart continuations stay quiet after desktop restart',
    () async {
      final packets = _connectorMultipartPackets();
      final shown = await _desktopAlertsFromCatchUp(
        packets,
        restartAfterHead: true,
      );
      final start = (packets.first['body']['content'] as String)
          .split(' ')
          .take(4)
          .join(' ');
      expect(shown.map((alert) => alert.body), [
        startsWith(start),
        'Later independent reply.',
      ]);
    },
  );

  test('marked head reaction after restart does not alert again', () async {
    final head = _connectorMultipartPackets().first;
    final shown = await _desktopAlertsFromCatchUp([
      head,
      _markedHeadReaction(head, sequence: 2),
    ], restartAfterHead: true);
    expect(shown.map((alert) => alert.body), [
      startsWith('wdsihld evypz'),
      'Later independent reply.',
    ]);
  });

  test('marked head first seen as a reaction still alerts once', () async {
    final head = _connectorMultipartPackets().first;
    final shown = await _desktopAlertsFromCatchUp([
      _markedHeadReaction(head, sequence: 1),
      _markedHeadReaction(head, sequence: 2),
    ], restartAfterHead: true);
    expect(shown.map((alert) => alert.body), [
      startsWith('wdsihld evypz'),
      'Later independent reply.',
    ]);
  });

  test(
    'co-committed head and reaction keep the original reply order',
    () async {
      final head = _connectorMultipartPackets().first;
      final original = protocolMap(head['body']);
      final marker = (head['preview'] as String).split('\n').last;
      final bytes = base64Url.decode(base64Url.normalize(marker));
      bytes[1] = 2;
      final reactionMember = bytes.sublist(bytes.length - 6);
      // The marker uses the original packet index. The head is index zero
      // and its reaction is index two, with an independent reply between them.
      reactionMember[0] = 4;
      final preview = base64Url.encode([...bytes, ...reactionMember]);
      final shown = await _desktopAlertsFromCatchUp([
        {
          'operation': 'events_result',
          'preview': 'uc-multipart/1\n${preview.replaceAll('=', '')}',
          'body': {
            'events': [
              original,
              _independentReply(head, sequence: 2)['body'],
              _markedHeadReaction(head, sequence: 3)['body'],
            ],
          },
        },
      ]);
      expect(shown.map((alert) => alert.body), [
        startsWith('wdsihld evypz'),
        'Middle independent reply.',
        'Later independent reply.',
      ]);
    },
  );

  test(
    'queued head preview survives a reaction before its body read',
    () async {
      final head = _connectorMultipartPackets().first;
      final shown = await _desktopAlertsFromCatchUp([
        head,
        _independentReply(head, sequence: 2),
        _markedHeadReaction(head, sequence: 3),
      ], holdHeadPreview: true);
      expect(shown.map((alert) => alert.body), [
        startsWith('wdsihld evypz'),
        'Middle independent reply.',
        'Later independent reply.',
      ]);
    },
  );

  test(
    'overlapping catch-up pages match multipart members by original index',
    () async {
      final head = _connectorMultipartPackets().first;
      final originalPage = _connectorMultipartPackets('requested-page').first;
      final shown = await _desktopAlertsFromCatchUp([head, originalPage]);
      expect(shown, hasLength(2));
      expect(shown.first.body, startsWith('wdsihld evypz'));
      expect(shown.last.body, 'Later independent reply.');
    },
  );

  test(
    'invalid multipart metadata leaves independent replies eligible',
    () async {
      final packets = _connectorMultipartPackets().take(2).toList();
      final marker = packets.last['preview'] as String;
      // Change an unused base64url padding bit without changing the member.
      packets.last['preview'] = '${marker.substring(0, marker.length - 1)}B';
      final shown = await _desktopAlertsFromCatchUp(packets);
      expect(shown.map((alert) => alert.body), [
        startsWith('wdsihld evypz'),
        startsWith('const line000'),
        'Later independent reply.',
      ]);
    },
  );

  test('unmarked edit preserves a saved continuation', () async {
    final packets = _connectorMultipartPackets().take(2).toList();
    final tail = packets.last;
    final shown = await _desktopAlertsFromCatchUp([
      ...packets,
      {
        ...tail,
        'preview': null,
        'body': {
          ...protocolMap(tail['body']),
          'type': 'message_edited',
          'eventId': '88888888-8888-4888-8888-888888888888',
          'sequence': 3,
        },
      },
    ]);
    expect(shown, hasLength(2));
    expect(shown.first.body, startsWith('wdsihld evypz'));
    expect(shown.last.body, 'Later independent reply.');
  });

  test(
    'unmarked distinct replies with matching timestamps each alert',
    () async {
      final packets = _connectorMultipartPackets().take(2).toList();
      for (final (index, packet) in packets.indexed) {
        // Older senders could use opaque IDs with suffixes and no member data.
        packet['preview'] = null;
        packet['body']['content'] = 'Independent reply ${index + 1}.';
      }
      final shown = await _desktopAlertsFromCatchUp(packets);
      expect(shown.map((alert) => alert.body), [
        'Independent reply 1.',
        'Independent reply 2.',
        'Later independent reply.',
      ]);
      expect(shown.map((alert) => alert.payload).toSet(), hasLength(3));
    },
  );

  test(
    'an edited or reacted answer alerts once; new answers and requests still alert',
    () async {
      final shown = await _desktopAlertsFromEdits();
      expect(shown.map((alert) => alert.body), [
        'First answer',
        'Other account answer',
        'Second answer',
        'Allow this action?',
        'Last answer',
      ]);
    },
  );

  test('a repeated message is suppressed and logs announced', () async {
    final h = _Harness();
    await h.service.start(() async {});
    await h.emit(1);
    await h.emit(2);
    h.replies.add(
      const HermesDesktopReplyBatch(
        replies: [
          HermesDesktopReply(
            bindingId: 2,
            conversationId: 7,
            eventId: '3',
            gatewayId: 'gw',
            channelId: 'channel',
          ),
        ],
        liveChats: {7},
      ),
    );
    await h.flush();
    expect(h.shown, hasLength(1));
    expect(h.logs.join(), contains('reason=announced'));
  });

  test('focused open chat suppresses and logs focused_chat', () async {
    final h = _Harness()..focused = true;
    await h.start();
    await h.emit(1);
    expect(h.shown, isEmpty);
    expect(h.logs.join(), contains('reason=focused_chat'));
  });

  test('focused other chat still notifies; opening clears the alert', () async {
    final h = _Harness()
      ..focused = true
      ..chat = 8;
    await h.start();
    await h.emit(1);
    expect(h.shown, hasLength(1));
    h.service.chatOpened(7);
    await h.service.flush();
    expect(h.cancelled, [h.shown.single.id]);
    expect(h.logs.join(), contains('operation=cleared'));
  });

  test('non-answer shows nothing and logs not_answer', () async {
    final h = _Harness()..text = '💬 Thinking';
    await h.start();
    await h.emit(1);
    expect(h.shown, isEmpty);
    expect(h.logs.join(), contains('reason=not_answer'));
  });

  test(
    'every shared Android preview vector has the same desktop trigger',
    () async {
      final cases =
          jsonDecode(
                File(
                  'test/fixtures/hermes_preview_cases.json',
                ).readAsStringSync(),
              )
              as List;
      for (final c in cases) {
        final h = _Harness()
          ..text = c['content'] as String
          ..prompt = c['kind'] == 'prompt' ? c['content'] as String : null
          ..media = c['kind'] == 'media' ? 'image' : null;
        await h.start();
        await h.emit(1);
        expect(
          h.shown.isNotEmpty,
          c['expectedClass'] != 'silent',
          reason: c['name'] as String,
        );
        await h.dispose();
      }
    },
  );

  test(
    'tap commits the message route before restoring the desktop window',
    () async {
      final h = _Harness();
      await h.start();
      await h.emit(1);
      h.taps.add(h.shown.single.payload);
      await h.flush();
      expect(h.order, ['route', 'restore']);
      final target = BackgroundStreamingService.messageTargetFromPayload(
        h.routed.single,
      );
      expect(target?.conversationId, 7);
      expect(target?.messageId, 11);
      expect(h.logs.join(), contains('operation=tap_routed'));
      expect(h.cancelled, [h.shown.single.id]);
    },
  );

  test(
    'focus can clear before the native tap arrives; tap still routes once',
    () async {
      final h = _Harness();
      await h.start();
      await h.emit(1);
      final payload = h.shown.single.payload;
      h.service.chatOpened(7);
      await h.service.flush();
      h.taps.add(payload);
      h.taps.add(payload);
      await h.flush();
      expect(h.routed, [payload]);
      expect(h.order, ['route', 'restore']);
    },
  );

  test(
    'anonymous uses Android generic copy; changing privacy clears previews',
    () async {
      final h = _Harness()..anonymous = true;
      await h.start();
      await h.emit(1);
      expect(h.shown.single.title, 'UnboundChat');
      expect(h.shown.single.body, 'New message');
      h.service.privacyChanged();
      await h.service.flush();
      expect(h.cancelled, [h.shown.single.id]);
    },
  );

  test('startup retracts journaled slots, including deleted chats', () async {
    final h = _Harness(savedJournal: {7, 90})..anonymous = true;
    await h.start();
    expect(h.cancelled, [8, 91]);
    expect(h.journal, isEmpty);
    expect(h.shown, isEmpty);
    expect(h.logs.join(), contains('reason=startup'));
  });

  test('anonymous startup reconciles slots predating the journal', () async {
    final h = _Harness()..anonymous = true;
    await h.service.start(() async {});
    await h.emit(1);
    expect(h.cancelled, [HermesDesktopNotifications.notificationId(7)]);
    expect(h.shown, isEmpty);
  });

  test(
    'failed cancellation retains durable authority for the next process',
    () async {
      final journal = <int>{7};
      final h = _Harness(savedJournal: journal)..fail = 'cancel';
      await h.start();
      expect(journal, {7});
      expect(h.logs.join(), contains('operation=clear'));
      expect(h.logs.join(), contains('errorCode=desktop_operation_failed'));
      final restarted = _Harness(savedJournal: journal);
      await restarted.start();
      expect(restarted.cancelled, [8]);
      expect(journal, isEmpty);
    },
  );

  test(
    'journal removal failure is logged and keeps cleanup authority',
    () async {
      final h = _Harness();
      await h.start();
      await h.emit(1);
      h.fail = 'journal_write';
      h.service.chatOpened(7);
      await h.service.flush();
      expect(h.cancelled, [8]);
      expect(h.journal, {7});
      expect(h.logs.join(), contains('operation=clear'));
      expect(h.logs.join(), contains('errorType=StateError'));
      expect(h.logs.join(), contains('errorCode=desktop_operation_failed'));
    },
  );

  test(
    'privacy change while journaling prevents private publication',
    () async {
      final h = _Harness();
      await h.start();
      h.journalGate = Completer<void>();
      h.replies.add(
        HermesDesktopReplyBatch(replies: [_reply(1)], liveChats: {7}),
      );
      await Future<void>.delayed(Duration.zero);
      h.service.privacyChanged();
      h.journalGate!.complete();
      await h.flush();
      expect(h.shown, isEmpty);
      expect(h.journal, isEmpty);
      expect(h.logs.join(), contains('reason=owner_or_privacy_changed'));
    },
  );

  test('journal capacity retracts a slot before admitting another', () async {
    final h = _Harness();
    await h.start();
    h.journal.addAll(List.generate(128, (n) => n + 100));
    // Simulate a process restart to load the durable journal.
    final restarted = _Harness(savedJournal: h.journal)..fail = 'cancel';
    await restarted.start();
    await restarted.emit(1);
    expect(restarted.shown, isEmpty);
    expect(restarted.journal, hasLength(128));
    expect(restarted.logs.join(), contains('reason=journal_capacity'));
  });

  test('initial saved history and duplicate events never re-alert', () async {
    final h = _Harness();
    await h.service.start(() async {});
    await h.emit(1);
    await h.emit(1);
    expect(h.shown, isEmpty);
    await h.emit(2);
    await h.emit(2);
    expect(h.shown, hasLength(1));
  });

  test(
    'opening a saved Hermes chat also clears its prior-process slot',
    () async {
      final h = _Harness();
      await h.service.start(() async {});
      await h.emit(1);
      expect(h.shown, isEmpty);
      h.service.chatOpened(7);
      await h.service.flush();
      expect(h.cancelled, [HermesDesktopNotifications.notificationId(7)]);
      h.service.chatOpened(9);
      await h.service.flush();
      expect(
        h.cancelled,
        hasLength(1),
        reason: 'Other engines keep their slots',
      );
    },
  );

  for (final phase in [
    'initialize',
    'journal_read',
    'journal_write',
    'read',
    'privacy',
    'strings',
    'show',
    'cancel',
    'restore',
    'route',
    'watch',
    'tap_stream',
    'dispose',
  ]) {
    test(
      '$phase failure is logged without message or exception content',
      () async {
        final h = _Harness();
        if (phase == 'initialize' || phase == 'journal_read') h.fail = phase;
        await h.start();
        if (phase != 'initialize' && phase != 'journal_read') {
          if (['cancel', 'restore', 'route', 'dispose'].contains(phase)) {
            await h.emit(1);
          }
          h.fail = phase;
          if (phase == 'cancel') {
            h.service.chatOpened(7);
          } else if (phase == 'restore' || phase == 'route') {
            h.taps.add(h.shown.single.payload);
          } else if (phase == 'watch') {
            h.replies.addError(StateError(_private));
          } else if (phase == 'tap_stream') {
            h.taps.addError(StateError(_private));
          } else if (phase == 'dispose') {
            await h.service.dispose();
          } else {
            await h.emit(1);
          }
          await h.flush();
        }
        final log = h.logs.join('\n');
        expect(log, contains('errorType=StateError'));
        expect(log, contains('errorCode=desktop_operation_failed'));
        expect(log, isNot(contains(_private)));
        expect(log, isNot(contains('Private title')));
        expect(log, isNot(contains('Private answer')));
        h.fail = null;
      },
    );
  }

  test('missing notification daemon degrades once and stops trying', () async {
    final h = _Harness()..fail = 'show';
    await h.start();
    await h.emit(1);
    await h.emit(2);
    expect(
      h.logs.where(
        (l) => l.contains('event=api.hermes_desktop_notification.degraded'),
      ),
      hasLength(1),
    );
    expect(h.showCalls, 1);
  });

  test(
    'watcher cancellation failure logs and still clears private alerts',
    () async {
      final source = StreamController<HermesDesktopReplyBatch>(
        onCancel: () => Future<void>.error(StateError(_private)),
      );
      final h = _Harness(replyStream: source.stream);
      await h.service.start(() async {});
      source.add(
        const HermesDesktopReplyBatch(
          replies: [],
          liveChats: {},
          baseline: true,
        ),
      );
      await h.flush();
      source.add(HermesDesktopReplyBatch(replies: [_reply(1)], liveChats: {7}));
      await h.flush();
      await h.service.dispose();
      expect(h.cancelled, [h.shown.single.id]);
      expect(h.logs.join(), contains('operation=dispose'));
      expect(h.logs.join(), contains('errorCode=desktop_operation_failed'));
      expect(h.logs.join(), isNot(contains(_private)));
      await source.close();
    },
  );

  for (final phase in ['initialize', 'read', 'show']) {
    test('$phase timeout logs unknown rather than failed', () async {
      final h = _Harness()..timeout = true;
      if (phase == 'initialize') h.fail = phase;
      await h.start();
      if (phase != 'initialize') {
        h.fail = phase;
        await h.emit(1);
      }
      final log = h.logs.join();
      expect(log, contains('event=api.hermes_desktop_notification.timed_out'));
      expect(log, contains('errorCode=desktop_operation_timed_out'));
      expect(
        log,
        isNot(contains('event=api.hermes_desktop_notification.failed')),
      );
      expect(log, isNot(contains(_private)));
    });
  }

  test('owner loss during lookup prevents private publication', () async {
    final h = _Harness();
    await h.start();
    h.readGate = Completer<void>();
    h.replies.add(
      HermesDesktopReplyBatch(replies: [_reply(1)], liveChats: {7}),
    );
    await Future<void>.delayed(Duration.zero);
    h.current = false;
    h.readGate!.complete();
    await h.flush();
    expect(h.shown, isEmpty);
    expect(h.logs.join(), contains('reason=owner_changed'));
  });

  test(
    'lifecycle logs kept hidden and inactive without changing mobile rule',
    () async {
      final h = _Harness();
      await h.start();
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
      ]) {
        h.service.didChangeAppLifecycleState(state);
        expect(
          h.logs.join(),
          contains('state=${state.name} simple=kept encrypted=kept'),
        );
      }
    },
  );
}

const _private = 'private-failure-content';

List<Map<String, dynamic>> _connectorMultipartPackets([String name = 'live']) {
  final fixture = protocolMap(
    jsonDecode(
      File('connector/test/fixtures/multipart/$name.json').readAsStringSync(),
    ),
  );
  return (fixture['packets'] as List).map(protocolMap).toList();
}

List<Map<String, dynamic>> _packetEvents(Map<String, dynamic> packet) {
  final body = protocolMap(packet['body']);
  return packet['operation'] == 'event'
      ? [body]
      : (body['events'] as List).map(protocolMap).toList();
}

Map<String, dynamic> _markedHeadReaction(
  Map<String, dynamic> head, {
  required int sequence,
}) {
  final original = protocolMap(head['body']);
  // The connector copies the current member and text onto a reaction edit.
  return {
    ...head,
    'body': {
      ...original,
      'type': 'message_edited',
      'eventId': '88888888-8888-4888-8888-88888888888$sequence',
      'sequence': sequence,
      'createdAt': (original['createdAt'] as int) + sequence,
      'metadata': {
        ...protocolMap(original['metadata']),
        'reactions': [
          {'actor': 'hermes', 'emoji': '👍'},
        ],
      },
    },
  };
}

Map<String, dynamic> _independentReply(
  Map<String, dynamic> head, {
  required int sequence,
}) => {
  ...head,
  'preview': null,
  'body': {
    ...protocolMap(head['body']),
    'eventId': '99999999-9999-4999-8999-999999999999',
    'messageId': 'middle-independent-answer',
    'sequence': sequence,
    'content': 'Middle independent reply.',
  },
};

Future<int> _queueCatchUpPage(
  RuntimeTestMailbox mailbox,
  Map<String, dynamic> packet,
) async {
  final events = [
    for (final event in _packetEvents(packet))
      {
        ...event,
        'gatewayId': mailbox.binding,
        'channelId': mailboxRoot,
        'conversationId': mailboxRoot,
        'conversation': mailboxDescriptor(mailboxRoot),
      },
  ];
  final sequence = events.last['sequence'] as int;
  // Keep the fixture metadata attached to its original page indices.
  final envelope = await mailbox.connector.queue({
    'kind': 'app_v3',
    'operation': 'events_result',
    'request_id': hex(randomBytes(16)),
    'scope': null,
    'preview': packet['preview'],
    'body': {
      'protocolVersion': 3,
      'deviceGeneration': mailboxGeneration,
      'kind': 'events',
      'events': events,
      'nextCursor': sequence,
    },
  }, now: 1);
  mailbox.envelopes.add(protocolMap(parseCanonical(envelope)));
  return sequence;
}

Future<List<HermesDesktopAlert>> _desktopAlertsFromCatchUp(
  List<Map<String, dynamic>> packets, {
  bool restartAfterHead = false,
  bool holdHeadPreview = false,
}) async {
  const binding = 'gw-vector';
  const laterReply = 'Later independent reply.';
  final f = await runtimeTestFixture();
  addTearDown(() async {
    await f.runtime.close();
    await f.db.close();
  });
  await f.runtime.start(runtimeTestRoutes);
  final actor = await f.runtime.gateway(binding);
  final repository = DriftHermesMessengerRepository(f.db);
  final firstAlert = Completer<void>();
  final firstPreview = Completer<void>();
  final releasePreview = Completer<void>();
  final laterAlert = Completer<void>();
  final shown = <HermesDesktopAlert>[];
  Future<HermesDesktopNotifications> startDesktop() async {
    final baseline = Completer<void>();
    final service = HermesDesktopNotifications(
      replies: watchHermesDesktopReplies(f.db).map((batch) {
        if (batch.baseline) baseline.complete();
        return batch;
      }),
      readReply: (reply) async {
        if (holdHeadPreview && !firstPreview.isCompleted) {
          firstPreview.complete();
          await releasePreview.future;
        }
        return readHermesDesktopReply(repository, reply);
      },
      show: (alert) async {
        shown.add(alert);
        if (!firstAlert.isCompleted) firstAlert.complete();
        if (alert.body == laterReply) laterAlert.complete();
      },
      cancel: (_) async {},
      visibility: () async => NotificationContentVisibility.showContent,
      strings: () => {'new_message': 'New message'},
      isFocused: () => false,
      openChat: () => null,
      isCurrent: () => true,
      restoreWindow: () async {},
      tapPayloads: const Stream.empty(),
      routeTap: (_) {},
      readJournal: () async => {},
      writeJournal: (_) async {},
    );
    addTearDown(() async {
      if (!releasePreview.isCompleted) releasePreview.complete();
      await service.dispose();
    });
    await service.start(() async {});
    await baseline.future.timeout(const Duration(seconds: 5));
    return service;
  }

  var service = await startDesktop();

  final lastEvent = _packetEvents(packets.last).last;
  for (final (index, packet) in [
    ...packets,
    {
      'operation': 'event',
      'preview': null,
      'body': {
        ...lastEvent,
        'type': 'message_created',
        'metadata': {
          'version': 2,
          'contentKind': 'text',
          'textFormat': 'markdown',
        },
        'sequence': (lastEvent['sequence'] as int) + 1,
        'messageId': 'independent-answer',
        'eventId': '77777777-7777-4777-8777-777777777777',
        'content': laterReply,
      },
    },
  ].indexed) {
    final sequence = await _queueCatchUpPage(f.mailbox, packet);
    await actor.poll();
    expect(
      (await repository.loadGatewayRecovery(binding))?.receiveCursor,
      sequence,
    );
    if (restartAfterHead && index == 0) {
      await firstAlert.future.timeout(const Duration(seconds: 5));
      await service.dispose();
      service = await startDesktop();
    }
    if (holdHeadPreview && index == 0) {
      await firstPreview.future.timeout(const Duration(seconds: 5));
    }
    if (holdHeadPreview && index == packets.length - 1) {
      releasePreview.complete();
    }
  }
  // The service serializes shows, so the final independent reply is a barrier.
  await laterAlert.future.timeout(const Duration(seconds: 5));
  await service.flush();
  return shown;
}

/// Live edits and reactions through the real store and reply source.
Future<List<HermesDesktopAlert>> _desktopAlertsFromEdits() async {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final repository = DriftHermesMessengerRepository(db);
  for (final (gateway, channel, name) in [
    ('gw', 'channel', 'Chat'),
    ('gw-b', 'channel-b', 'Other'),
  ]) {
    await repository.bindChannel(
      gatewayId: gateway,
      channelId: channel,
      displayName: name,
      localDeviceId: 'device',
    );
  }
  final baseline = Completer<void>();
  final emitted = <String, Completer<void>>{};
  Completer<void> emittedEvent(String event) =>
      emitted.putIfAbsent(event, Completer<void>.new);
  final shown = <HermesDesktopAlert>[];
  final service = HermesDesktopNotifications(
    replies: watchHermesDesktopReplies(db).map((batch) {
      if (batch.baseline) baseline.complete();
      for (final reply in batch.replies) {
        final done = emittedEvent(reply.eventId);
        if (!done.isCompleted) done.complete();
      }
      return batch;
    }),
    readReply: (reply) => readHermesDesktopReply(repository, reply),
    show: (alert) async => shown.add(alert),
    cancel: (_) async {},
    visibility: () async => NotificationContentVisibility.showContent,
    strings: () => {'new_message': 'New message', 'needs_input': 'Needs input'},
    isFocused: () => false,
    openChat: () => null,
    isCurrent: () => true,
    restoreWindow: () async {},
    tapPayloads: const Stream.empty(),
    routeTap: (_) {},
    readJournal: () async => {},
    writeJournal: (_) async {},
  );
  addTearDown(() async {
    await service.dispose();
    await db.close();
  });
  await service.start(() async {});
  await baseline.future.timeout(const Duration(seconds: 5));

  Future<void> receive(
    String gateway,
    String event,
    String message,
    int sequence,
    String text, {
    bool edit = false,
    HermesRichEventMetadata? metadata,
    HermesPrompt? prompt,
  }) async {
    await repository.applyRemoteEventBatch(
      gatewayId: gateway,
      nextCursor: sequence,
      events: [
        HermesRemoteEvent(
          kind: edit
              ? HermesRemoteEventKind.edit
              : HermesRemoteEventKind.message,
          channelId: gateway == 'gw' ? 'channel' : 'channel-b',
          eventId: event,
          relayMessageId: message,
          sequence: sequence,
          direction: HermesMessageDirection.inbound,
          text: text,
          createdAt: DateTime.utc(2026, 12, 14, 12, 0, sequence),
          metadata: metadata,
          prompt: prompt,
        ),
      ],
    );
    // One delivery per watcher batch, handled before the next event commits.
    await emittedEvent(event).future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    await service.flush();
  }

  await receive('gw-b', 'b-1', 'b-msg', 1, '💬 Thinking');
  await receive('gw', 'a-1', 'first', 1, '💬 Thinking');
  await receive('gw', 'a-2', 'first', 2, 'First answer', edit: true);
  await receive('gw', 'a-3', 'first', 3, 'First answer, longer', edit: true);
  await receive(
    'gw',
    'a-4',
    'first',
    4,
    'First answer, longer',
    edit: true,
    metadata: const HermesRichEventMetadata(
      version: 2,
      textFormat: HermesTextFormat.plain,
      reactions: HermesMetadataField<List<HermesReaction>>.present([
        HermesReaction(actor: HermesReactionActor.hermes, emoji: '✅'),
      ]),
    ),
  );
  await receive('gw-b', 'b-2', 'b-msg', 2, 'Other account answer', edit: true);
  await receive('gw', 'a-5', 'second', 5, 'Second answer');
  await receive(
    'gw',
    'a-6',
    'prompt',
    6,
    'Allow this action?',
    prompt: HermesPrompt(
      body: 'Allow this action?',
      promptId: 'abcdef.12345678',
      kind: HermesPromptKind.approval,
      options: const [
        HermesPromptOption(
          id: 'once',
          label: 'Allow Once',
          style: HermesPromptOptionStyle.primary,
        ),
        HermesPromptOption(
          id: 'deny',
          label: 'Deny',
          style: HermesPromptOptionStyle.danger,
        ),
      ],
      state: HermesPromptState.open,
      ownerEvidence: HermesPromptOwnerEvidence.matching,
      selectedOptionId: null,
    ),
  );
  await receive('gw', 'a-7', 'second', 7, 'Second answer, edited', edit: true);
  await receive('gw', 'a-8', 'last', 8, 'Last answer');
  return shown;
}

HermesDesktopReply _reply(int n) => HermesDesktopReply(
  bindingId: n,
  conversationId: 7,
  eventId: '$n',
  gatewayId: 'gw',
  channelId: 'channel',
);

final class _Harness {
  _Harness({
    Stream<HermesDesktopReplyBatch>? replyStream,
    Set<int>? savedJournal,
  }) : journal = savedJournal ?? {} {
    logs = captureServiceFailureLogs();
    service = HermesDesktopNotifications(
      replies: replyStream ?? replies.stream,
      readJournal: () async {
        _check('journal_read');
        return {...journal};
      },
      writeJournal: (next) async {
        _check('journal_write');
        await journalGate?.future;
        journal
          ..clear()
          ..addAll(next);
      },
      readReply: (reply) async {
        _check('read');
        await readGate?.future;
        return HermesNotificationMessage(
          conversationId: 7,
          localMessageId: 10 + int.parse(reply.eventId),
          title: 'Private title',
          text: text,
          inboundAssistant: true,
          promptBody: prompt,
          mediaKind: media,
        );
      },
      show: (alert) async {
        showCalls++;
        _check('show');
        expect(
          journal,
          contains(7),
          reason: 'Journal must precede publication',
        );
        shown.add(alert);
      },
      cancel: (id) async {
        _check('cancel');
        _check('dispose');
        cancelled.add(id);
      },
      visibility: () async {
        _check('privacy');
        return anonymous
            ? NotificationContentVisibility.anonymous
            : NotificationContentVisibility.showContent;
      },
      strings: () {
        _check('strings');
        return {
          'new_message': 'New message',
          'needs_input': 'Needs input',
          'media_image': 'Image',
        };
      },
      isFocused: () => focused,
      openChat: () => chat,
      isCurrent: () => current,
      restoreWindow: () async {
        _check('restore');
        order.add('restore');
      },
      tapPayloads: taps.stream,
      routeTap: (payload) {
        _check('route');
        routed.add(payload);
        order.add('route');
      },
    );
    addTearDown(dispose);
  }
  final replies = StreamController<HermesDesktopReplyBatch>.broadcast();
  final taps = StreamController<String?>.broadcast();
  final Set<int> journal;
  final shown = <HermesDesktopAlert>[];
  final cancelled = <int>[];
  final routed = <String>[];
  final order = <String>[];
  late List<String> logs;
  late HermesDesktopNotifications service;
  String? fail, prompt, media;
  String text = 'Private answer';
  int? chat = 7;
  bool focused = false, anonymous = false, current = true;
  bool timeout = false;
  int showCalls = 0;
  bool primed = false;
  int? lastEvent;
  Completer<void>? readGate, journalGate;
  void _check(String phase) {
    if (fail == phase) {
      if (timeout) throw TimeoutException(_private);
      throw StateError(_private);
    }
  }

  Future<void> start() async {
    await service.start(() async => _check('initialize'));
    replies.add(
      const HermesDesktopReplyBatch(replies: [], liveChats: {}, baseline: true),
    );
    primed = true;
    await flush();
  }

  Future<void> emit(int n) async {
    if (lastEvent == n) return;
    lastEvent = n;
    replies.add(
      HermesDesktopReplyBatch(
        replies: [_reply(n)],
        liveChats: {7},
        baseline: !primed,
      ),
    );
    primed = true;
    await flush();
  }

  Future<void> flush() async {
    await Future<void>.delayed(Duration.zero);
    await service.flush();
  }

  Future<void> dispose() async {
    fail = null;
    await service.dispose();
    if (!replies.isClosed) await replies.close();
    if (!taps.isClosed) await taps.close();
  }
}
