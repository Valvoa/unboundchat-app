// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// Actual service and Android MethodChannel serialization; no real OS delivery.
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/task_reminder_binding.dart';
import '../../../../../helpers/research_evaluation/evaluation_local_capability_bindings.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late FlutterLocalNotificationsPlatform previous;
  final pending = <int, Map<String, Object?>>{};
  final calls = <MethodCall>[];
  var unavailable = false;
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    AndroidFlutterLocalNotificationsPlugin.registerWith();
  });
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    previous = FlutterLocalNotificationsPlatform.instance;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    pending.clear();
    calls.clear();
    unavailable = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call);
          if (unavailable) {
            throw MissingPluginException('controlled plugin unavailable');
          }
          final args = call.arguments is Map
              ? (call.arguments as Map).cast<String, Object?>()
              : <String, Object?>{};
          switch (call.method) {
            case 'canScheduleExactNotifications':
            case 'requestExactAlarmsPermission':
              return false;
            case 'initialize':
              return true;
            case 'requestNotificationsPermission':
              return true;
            case 'areNotificationsEnabled':
              return true;
            case 'pendingNotificationRequests':
              return pending.values.toList();
            case 'zonedSchedule':
              pending[args['id'] as int] = {
                for (final key in ['id', 'title', 'body', 'payload'])
                  key: args[key],
              };
              return null;
            case 'show':
              return null;
            case 'cancel':
              pending.remove(args['id']);
              return null;
            default:
              throw StateError(
                'unexpected controlled plugin method ${call.method}',
              );
          }
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    FlutterLocalNotificationsPlatform.instance = previous;
    debugDefaultTargetPlatformOverride = null;
  });

  AgentReminderService service({bool permission = true, DateTime? now}) =>
      AgentReminderService(
        channelName: () => 'Controlled fixture',
        channelDescription: () => 'Controlled fixture',
        notifications: FlutterLocalNotificationsPlugin(),
        platform: TargetPlatform.android,
        clock: () => now ?? DateTime.utc(2030, 1, 1),
        enabled: () => true,
        requestNotificationPermission: () async => permission,
        notificationPermissionStatus: () async => permission,
      );

  Future<void> run(ResearchEvaluationHarness h, int chat) async {
    await h.facade.send(
      RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: 'Controlled local reminder operations.',
        model: evaluationModel,
        identity: h.db.localDataIdentity,
      ),
    );
    await h.facade
        .watchTurn(chat)
        .firstWhere((s) => !s.active && s.lastStopReason != null)
        .timeout(const Duration(seconds: 20));
  }

  test(
    'native reminder schedule list cancel and notify reach controlled real plugin channel',
    () async {
      final reminders = service();
      var step = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'native-reminder-channel',
        reminders: reminders,
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.fullyAutonomous,
        ),
        additionalExecutors: evaluationLocalReminderBindings,
        reasoner: (_) async {
          step++;
          final tool = switch (step) {
            1 => 'reminder',
            2 => 'reminder',
            3 => 'reminder',
            4 => 'send_notification',
            _ => null,
          };
          final args = switch (step) {
            1 => {
              'action': 'create',
              'title': 'Controlled reminder',
              'body': 'Bounded fixture',
              'at': '2030-01-02T09:00:00Z',
              'repeat': 'daily',
            },
            2 => {'action': 'list'},
            3 => {'action': 'cancel', 'reminder_id': pending.keys.single},
            4 => {'title': 'Controlled notify', 'body': 'No real OS delivery'},
            _ => <String, Object?>{},
          };
          return {
            'content': tool == null ? 'Controlled complete.' : '',
            'complete': tool == null,
            'tool_calls': [
              if (tool != null)
                {'name': tool, 'arguments_json': jsonEncode(args)},
            ],
          };
        },
      );
      try {
        final chat = await h.createChat();
        await run(h, chat);
        expect(step, 5);
        expect(pending, isEmpty);
        final schedule =
            calls.singleWhere((c) => c.method == 'zonedSchedule').arguments
                as Map;
        // c5 introduced account binding; the pre-c5 bare chat route is stale.
        expect(
          schedule['payload'],
          'chatReminderV2:["guest",$chat,${schedule['id']},false]',
        );
        expect(schedule['payload'], isNot(contains('Controlled reminder')));
        expect(schedule['payload'], isNot(contains('Bounded fixture')));
        expect(schedule['matchDateTimeComponents'], isNotNull);
        expect(schedule['scheduledDateTime'], contains('2030-01-02T09:00:00'));
        expect(calls.where((c) => c.method == 'cancel'), hasLength(1));
        expect(calls.where((c) => c.method == 'show'), hasLength(1));
        final toolMessages =
            ((h.model.requests[2]['payload'] as Map)['messages'] as List)
                .cast<Map>()
                .where((m) => m['role'] == 'tool');
        expect(jsonEncode(toolMessages.last), contains('Controlled reminder'));
      } finally {
        await h.close();
      }
    },
  );

  test(
    'native reminder denied permission delivers refusal without plugin effects',
    () async {
      var step = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'native-reminder-denied',
        reminders: service(),
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
        additionalExecutors: evaluationLocalReminderBindings,
        reasoner: (_) async => {
          'content': step++ == 0 ? '' : 'Denial acknowledged.',
          'complete': step > 1,
          'tool_calls': [
            if (step == 1)
              {
                'name': 'reminder',
                'arguments_json': jsonEncode({
                  'action': 'create',
                  'title': 'Denied fixture',
                  'body': 'Controlled refusal',
                  'at': '2030-01-02T09:00:00Z',
                }),
              },
          ],
        },
      );
      try {
        final chat = await h.createChat();
        final running = run(h, chat);
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        var applied = false;
        while (!applied) {
          if (DateTime.now().isAfter(deadline)) {
            throw StateError('controlled_reminder_permission_deadline');
          }
          final session = await h.sessions.getChatSession(chat);
          final id = session?.activeTurnRunId;
          final pause = id == null ? null : await h.runs.pauses.get(id);
          if (pause != null) {
            expect(pause.permissionCategory, 'device_notification');
            final update = await h.permissions.denyForRun(
              runId: id!,
              category: AgentPermissionCategory.deviceNotification,
              scope: pause.permissionScope,
            );
            expect(update.applied, true);
            applied = true;
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }
        await running;
        expect(calls, isEmpty);
        expect(pending, isEmpty);
        final tools =
            ((h.model.requests.last['payload'] as Map)['messages'] as List)
                .cast<Map>()
                .where((m) => m['role'] == 'tool');
        expect(jsonEncode(tools.toList()), contains('Permission denied'));
      } finally {
        await h.close();
      }
    },
  );

  for (final scenario in ['past_time', 'plugin_unavailable']) {
    test(
      'native reminder $scenario refuses schedule without OS effect',
      () async {
        unavailable = scenario == 'plugin_unavailable';
        var step = 0;
        final h = await ResearchEvaluationHarness.create(
          runId: 'reminder-$scenario',
          reminders: service(),
          chatSettings: AgentChatSettings(
            autonomy: AgentAutonomyMode.fullyAutonomous,
          ),
          additionalExecutors: evaluationLocalReminderBindings,
          reasoner: (_) async => {
            'content': step++ == 0 ? '' : 'Refusal acknowledged.',
            'complete': step > 1,
            'tool_calls': [
              if (step == 1)
                {
                  'name': 'reminder',
                  'arguments_json': jsonEncode({
                    'action': 'create',
                    'title': 'Controlled',
                    'body': 'Controlled refusal',
                    'at': scenario == 'past_time'
                        ? '2029-12-31T09:00:00Z'
                        : '2030-01-02T09:00:00Z',
                  }),
                },
            ],
          },
        );
        try {
          await run(h, await h.createChat());
          expect(pending, isEmpty);
          expect(
            calls.where(
              (c) => c.method == 'zonedSchedule' || c.method == 'show',
            ),
            isEmpty,
          );
          final tools =
              ((h.model.requests.last['payload'] as Map)['messages'] as List)
                  .cast<Map>()
                  .where((m) => m['role'] == 'tool');
          expect(
            jsonEncode(tools.last),
            contains(
              scenario == 'past_time' ? 'past_time' : 'unsupported_on_platform',
            ),
          );
        } finally {
          await h.close();
        }
      },
    );
  }

  test(
    'same reminder service reconciles actual native task create complete and persisted intent',
    () async {
      final now = DateTime.now().toUtc();
      final due = now.add(const Duration(days: 2));
      final reminders = service(now: now);
      var step = 0;
      String? uuid;
      final h = await ResearchEvaluationHarness.create(
        runId: 'task-native-reminder',
        reminders: reminders,
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.fullyAutonomous,
        ),
        additionalExecutors: evaluationLocalReminderBindings,
        reasoner: (request) async {
          step++;
          if (step == 2) {
            final messages = ((request['payload'] as Map)['messages'] as List)
                .cast<Map>()
                .where((m) => m['role'] == 'tool');
            uuid = TaskReminderBinding.parse(
              pending.values.single['payload'] as String,
            )!.taskUuid;
            expect(jsonEncode(messages.toList()), contains(uuid));
          }
          return {
            'content': step == 3 ? 'Controlled task completed.' : '',
            'complete': step == 3,
            'tool_calls': [
              if (step < 3)
                {
                  'name': 'tasks',
                  'arguments_json': jsonEncode({
                    'operations': [
                      step == 1
                          ? {
                              'action': 'create',
                              'title': 'Controlled reminder task',
                              'due_at': due.toIso8601String(),
                              'remind': true,
                            }
                          : {'action': 'complete', 'id': uuid},
                    ],
                  }),
                },
            ],
          };
        },
      );
      try {
        await run(h, await h.createChat());
        expect(step, 3);
        expect(uuid, isNotNull);
        final schedule =
            calls.singleWhere((c) => c.method == 'zonedSchedule').arguments
                as Map;
        final binding = TaskReminderBinding.parse(
          schedule['payload'] as String,
        )!;
        expect(binding.taskUuid, uuid);
        expect(binding.revision, greaterThanOrEqualTo(0));
        expect(pending, isEmpty);
        expect(calls.where((c) => c.method == 'cancel'), isNotEmpty);
        final rows = await h.db.select(h.db.tasks).get();
        expect(rows, hasLength(1));
        expect(rows.single.taskUuid, uuid);
      } finally {
        await h.close();
      }
    },
  );
}
