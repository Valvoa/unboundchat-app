// SPDX-License-Identifier: MIT
import '../../../helpers/agent_tool_label_fixture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events/agent_tool_argument_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AnalyticsService().setEnabled(true);
  });

  test('releaseVisible tool arguments reach RPC under consent only', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (_, params) async {
        calls.add(params);
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    final oldSettings = logger.settings;
    logger.installRemoteSink(analytics);
    logger.updateSettings(const LogSettings(loggingEnabled: false));
    addTearDown(() {
      logger.clearRemoteSink();
      logger.updateSettings(oldSettings);
    });
    void reject({String toolName = 'read_file'}) => ToolArgumentLogScope(
      toolName: toolName,
      toolLabel: toolName == 'read_file'
          ? registeredToolLabel(toolName)
          : registeredToolLabel('unregistered'),
      arguments: {
        'path': 'PRIVATE',
        'patient_alice_hiv_positive': true,
        'tasks': [
          {'patient_bob_private_diagnosis': true},
        ],
      },
      schema: const {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'tasks': {'type': 'array'},
        },
        'additionalProperties': false,
      },
      logger: logger,
    ).record('invalid_arguments');
    reject();
    await Future<void>.delayed(Duration.zero);
    expect(calls, hasLength(1));
    expect(calls.single['p_event'], 'agent.tool_arguments.degraded');
    expect(calls.single['p_fields'].toString(), isNot(contains('PRIVATE')));
    expect(calls.single['p_fields'], containsPair('tool', 'read_file'));
    expect(calls.single.toString(), isNot(contains('patient_alice')));
    expect(calls.single.toString(), isNot(contains('patient_bob')));
    expect(
      calls.single['p_fields'],
      containsPair('offendingPath', 'root.other'),
    );
    calls.clear();
    reject(toolName: 'patient_alice_hiv_positive');
    await Future<void>.delayed(Duration.zero);
    expect(calls.single['p_fields'], containsPair('tool', 'unknown_tool'));
    expect(calls.single.toString(), isNot(contains('patient_alice')));
    await analytics.setEnabled(false);
    calls.clear();
    reject();
    await Future<void>.delayed(Duration.zero);
    expect(calls, isEmpty);
  });

  test(
    'remote error fields use a stable category, local detail stays local',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, params) async {
          calls.add(params);
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      final logger = AppLogger.instance;
      logger.installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);
      logger.event(
        LogEvents.chatSendMessageFailed,
        error: StateError('PRIVATE'),
        fields: {
          'errorRuntimeType': LogValue.errorType(StateError('PRIVATE')),
          'failureType': LogValue.errorType(StateError('PRIVATE')),
          'reason': LogValue.errorType(StateError('PRIVATE')),
          'detail': LogValue.token('PRIVATE_TEXT'),
        },
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls.single['p_error_code'], 'unknown_chat');
      expect(
        calls.single['p_fields'],
        containsPair('errorRuntimeType', 'unknown_chat'),
      );
      expect(
        calls.single['p_fields'],
        containsPair('failureType', 'unknown_chat'),
      );
      expect(calls.single['p_fields'], containsPair('reason', 'unknown_chat'));
      expect(calls.single.toString(), isNot(contains('StateError')));
      expect(calls.single['p_fields'], isNot(contains('detail')));
      expect(calls.single.toString(), isNot(contains('PRIVATE')));
    },
  );

  test('checkpoint fallback is stable in obfuscated builds', () {
    expect(
      syncCheckpointFields(
        stage: 'test',
        status: _Status.failed,
        elapsed: Duration.zero,
        error: StateError('PRIVATE'),
      )['errorCode']!.encoded,
      'unknown_sync',
    );
    expect(
      recoveryCheckpointFields(
        operation: _Status.failed,
        stage: 'test',
        status: _Status.failed,
        elapsed: Duration.zero,
        error: StateError('PRIVATE'),
      )['errorCode']!.encoded,
      'unknown_recovery',
    );
  });
}

enum _Status { failed }
