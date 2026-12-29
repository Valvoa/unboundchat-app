// SPDX-License-Identifier: MIT
// Actual live saved-wait continuation; not durable restart/process recovery.
// No model or OS notification calls.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(AndroidFlutterLocalNotificationsPlugin.registerWith);
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'live native saved-wait double permission pause preserves index and one commit',
    () async {
      final output = Platform.environment['UNBOUND_TASK_RESTART_OUTPUT'];
      if (output != null) {
        if (await FileSystemEntity.type(output, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw StateError('Output exists; dispatch refused');
        }
        await Directory(output).create();
      }
      final previous = FlutterLocalNotificationsPlatform.instance;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      var schedules = 0;
      var cancellations = 0;
      final notifications = <int, Map<String, Object?>>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'canScheduleExactNotifications' ||
                call.method == 'requestExactAlarmsPermission') {
              return false;
            }
            if (call.method == 'initialize') return true;
            if (call.method == 'pendingNotificationRequests') {
              return notifications.values.toList();
            }
            if (call.method == 'cancel') {
              cancellations++;
              final args = call.arguments;
              notifications.remove(args is Map ? args['id'] : args);
              return null;
            }
            if (call.method == 'zonedSchedule') {
              schedules++;
              final args = Map<String, Object?>.from(call.arguments as Map);
              notifications[args['id'] as int] = {
                for (final key in ['id', 'title', 'body', 'payload'])
                  key: args[key],
              };
              return null;
            }
            throw StateError('Unexpected native reminder method');
          });
      final reminders = AgentReminderService(
        channelName: () => 'Controlled restart',
        channelDescription: () => 'Synthetic OS sink',
        notifications: FlutterLocalNotificationsPlugin(),
        platform: TargetPlatform.android,
        notificationPermissionStatus: () async => true,
        requestNotificationPermission: () async => true,
      );
      var calls = 0;
      String? id;
      final h = await ResearchEvaluationHarness.create(
        runId: 'task-double-pause-native',
        nativePermissionPreview: true,
        reminders: reminders,
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
        reasoner: (request) async {
          calls++;
          if (calls == 2) {
            expect(
              jsonEncode((request['payload'] as Map)['messages']),
              contains('Updated through native authority'),
            );
          }
          return {
            'content': calls == 2 ? 'Controlled result observed.' : '',
            'complete': calls == 2,
            'tool_calls': [
              if (calls == 1)
                {
                  'name': 'tasks',
                  'arguments_json': jsonEncode({
                    'operations': [
                      {
                        'action': 'update',
                        'id': id,
                        'title': 'Updated through native authority',
                      },
                    ],
                  }),
                },
            ],
          };
        },
      );
      int? run;
      final observations = <Map<String, Object?>>[];
      Future<AgentPauseRecord> pending(String category) async {
        // Watch committed pause rows. The run is retained while permission is
        // pending, so no polling cadence or host scheduling budget is needed.
        final rows =
            await (h.db.select(h.db.agentPermissionPauses)
                  ..where((row) => row.permissionCategory.equals(category)))
                .watch()
                .firstWhere((rows) => rows.isNotEmpty);
        // This harness owns one chat. The first saved pause also establishes
        // its run; send() can return before activeTurnRunId is published.
        if (run != null) expect(rows.single.runId, run);
        run = rows.single.runId;
        final pause = await h.runs.pauses.get(run!);
        expect(pause, isNotNull);
        expect(pause!.permissionCategory, category);
        return pause;
      }

      try {
        final at = DateTime.now().add(const Duration(days: 2));
        final seed = await DriftTasksRepository(h.db, reminders: reminders)
            .apply([
              TaskCreate(title: 'Existing reminder', dueAt: at, remindAt: at),
            ], actor: TaskActor.user);
        expect(seed.success, true);
        id = seed.changed.single.uuid;
        expect(schedules, 1);
        expect(notifications, hasLength(1));
        schedules = 0;
        cancellations = 0;
        final before = (await h.db.select(h.db.tasks).get()).single.toJson();
        final chat = await h.createChat();
        final started = await h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text: 'Update the controlled task title.',
            model: evaluationModel,
            identity: h.db.localDataIdentity,
          ),
        );
        final current = await h.sessions.getChatSession(chat);
        run = current!.activeTurnRunId;
        expect(started.status, RuntimeSendStatus.started);
        final first = await pending(
          AgentPermissionCategory.memoryWrite.jsonName,
        );
        observations.add({
          'phase': 'first',
          'capability': first.capability,
          'tool_call_id': first.toolCallId,
          'continuation': first.continuation,
        });
        expect(first.continuation!['invocationIndex'], 0);
        expect((await h.db.select(h.db.tasks).get()).single.toJson(), before);
        final grant = await h.permissions.allowOnceForRun(
          runId: run!,
          category: AgentPermissionCategory.memoryWrite,
          scope: first.permissionScope,
        );
        expect(grant.applied, true);
        final second = await pending(
          AgentPermissionCategory.deviceNotification.jsonName,
        );
        observations.add({
          'phase': 'second',
          'capability': second.capability,
          'tool_call_id': second.toolCallId,
          'continuation': second.continuation,
        });
        if (output != null) {
          await File('$output/saved-pauses.json').writeAsString(
            jsonEncode({
              'observations': observations,
              'schedules_before_second_grant': schedules,
              'rows_unchanged':
                  jsonEncode(
                    (await h.db.select(h.db.tasks).get()).single.toJson(),
                  ) ==
                  jsonEncode(before),
            }),
          );
        }
        expect(
          second.continuation!['invocationIndex'],
          1,
          reason:
              'Secondary native kernel invocation must not reuse first paused index',
        );
        expect(second.toolCallId, isNot(first.toolCallId));
        expect(schedules, 0);
        expect(cancellations, 0);
        final notifyGrant = await h.permissions.allowOnceForRun(
          runId: run!,
          category: AgentPermissionCategory.deviceNotification,
          scope: second.permissionScope,
        );
        expect(notifyGrant.applied, true);
        await h.facade
            .watchTurn(chat)
            .firstWhere((s) => !s.active && s.lastStopReason != null);
        expect(calls, 2);
        expect(schedules, 1);
        expect(cancellations, 1);
        expect(notifications, hasLength(1));
        final row = (await h.db.select(h.db.tasks).get()).single;
        expect(row.title, 'Updated through native authority');
        // Unsynced tasks retain revision zero; native effects are checked above.
        expect(row.localRevision, 0);
      } finally {
        await h.close();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, null);
        FlutterLocalNotificationsPlatform.instance = previous;
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
