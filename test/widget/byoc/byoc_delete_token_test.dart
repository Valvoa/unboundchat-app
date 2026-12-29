// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../unit/features/byoc/fixtures.dart';
import 'byoc_setup_screen_test.dart' show pumpSetup;

const _token = 'private-canary-delete-token';
const _field = ValueKey('byoc-delete-token');

Future<ByocSetupController> _ready(
  SetupFixture fixture, {
  bool reopen = true,
  CloudChoice provider = CloudChoice.hetzner,
}) async {
  final first = fixture.controller();
  await first.initialize();
  first.choose(provider);
  await first.validateToken('fixture-token', remember: false);
  await chooseFixtureModel(first);
  await first.confirmCreate(confirmed: true);
  if (!reopen) {
    addTearDown(first.dispose);
    return first;
  }
  first.dispose();
  final controller = fixture.controller();
  addTearDown(controller.dispose);
  await controller.initialize();
  expect(controller.stage, SetupStage.done);
  expect(controller.needsToken, isTrue);
  return controller;
}

Future<void> _openDelete(WidgetTester tester) async {
  final button = find.byKey(const ValueKey('byoc-delete'));
  expect(tester.widget<TextButton>(button).onPressed, isNotNull);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  for (final provider in CloudChoice.values) {
    testWidgets('${provider.name} done without token prompts before deletion', (
      tester,
    ) async {
      final fixture = SetupFixture();
      final controller = await _ready(fixture, provider: provider);
      await pumpSetup(tester, controller);
      await _openDelete(tester);
      expect(find.text('Delete server'), findsNWidgets(2));
      expect(
        find.textContaining('Delete this server and its firewall?'),
        findsOneWidget,
      );
      final field = tester.widget<TextField>(find.byKey(_field));
      expect(field.obscureText, isTrue);
      expect(field.maxLines, 1);
      expect(field.autocorrect, isFalse);
      expect(field.enableSuggestions, isFalse);
      expect(field.enableIMEPersonalizedLearning, isFalse);
      expect(field.autofillHints, isEmpty);
      expect(field.textDirection, TextDirection.ltr);
      expect(
        field.decoration!.helperText,
        'Paste your ${controller.providerName} token again. It is used once to delete this server and is not saved.',
      );
      final confirm = find.widgetWithText(FilledButton, 'Delete');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.enterText(find.byKey(_field), '   ');
      await tester.pump();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.enterText(find.byKey(_field), _token);
      await tester.pump();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.enterText(find.byKey(_field), '');
      await tester.pump();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(fixture.cloud.deletes + fixture.ocean.deletes, 0);
      expect(controller.stage, SetupStage.done);
    });
  }

  testWidgets('valid one-use token deletes without saving it', (tester) async {
    final fixture = SetupFixture();
    final controller = await _ready(fixture);
    final cloud = _TokenCloud()..server = fixture.cloud.server;
    controller.clients[CloudChoice.hetzner] = cloud;
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await pumpSetup(tester, controller);
    await _openDelete(tester);
    await tester.enterText(find.byKey(_field), '  $_token  ');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.byKey(_field), findsNothing);
    expect(cloud.deletionToken, _token);
    expect(cloud.deletes, 1);
    expect(controller.stage, SetupStage.cancelled);
    expect(controller.needsToken, isTrue);
    expect(fixture.tokens.writes, 0);
    expect(fixture.tokens.values, isEmpty);
    final events = logs.lines.where(
      (line) => line.contains('operation=byoc_delete_token '),
    );
    expect(events, hasLength(2));
    expect(events.first, contains('state=started'));
    expect(events.last, contains('state=ok'));
    expect(logs.lines.join(), isNot(contains(_token)));
  });

  testWidgets('invalid one-use token shows error and retains the agent', (
    tester,
  ) async {
    final fixture = SetupFixture();
    final controller = await _ready(fixture);
    final operation = controller.operationId;
    fixture.cloud.failure = const ByocException(ByocFailure.invalidToken);
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await pumpSetup(tester, controller);
    await _openDelete(tester);
    await tester.enterText(find.byKey(_field), _token);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(
      find.text('This token is not valid. Paste a new one.'),
      findsOneWidget,
    );
    expect(controller.stage, SetupStage.done);
    expect(controller.operationId, operation);
    expect(controller.serverId, '42');
    expect(fixture.cloud.server, isNotNull);
    expect(fixture.cloud.deletes, 0);
    expect(fixture.tokens.writes, 0);
    expect(controller.needsToken, isTrue);
    final events = logs.lines.where(
      (line) => line.contains('operation=byoc_delete_token '),
    );
    expect(events, hasLength(2));
    expect(events.first, contains('state=started'));
    expect(
      events.last,
      allOf(
        contains('state=failed'),
        contains('reason=byoc_invalid_token'),
        contains('errorCode=byoc_invalid_token'),
      ),
    );
    expect(logs.lines.join(), isNot(contains(_token)));
  });

  testWidgets(
    'token in memory keeps the existing confirmation without a field',
    (tester) async {
      final fixture = SetupFixture();
      final controller = await _ready(fixture, reopen: false);
      await pumpSetup(tester, controller);
      await _openDelete(tester);
      expect(find.byKey(_field), findsNothing);
      final confirm = find.widgetWithText(FilledButton, 'Delete');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(fixture.cloud.deletes, 1);
      expect(controller.stage, SetupStage.cancelled);
    },
  );
}

class _TokenCloud extends FakeCloud {
  String? deletionToken;

  @override
  Future<void> deleteServer(String token, String serverId) async {
    deletionToken = token;
    await super.deleteServer(token, serverId);
  }
}
