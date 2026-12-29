// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../helpers/test_database.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_activity_test_support.dart';

class _RecordingPermissionActions extends NoopPermissionActions {
  int allowed = 0;
  int denied = 0;

  @override
  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    allowed++;
  }

  @override
  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    denied++;
  }
}

const _urlWritten = 'The agent wants to open this address it wrote itself:';

AgentRunDetailState _detail(
  String scope, {
  String? urlProvenance,
  String destination = 'https://made-up.test/report',
  String? sshTargetId,
  bool pageReadTask = false,
  AgentRun? persistedRun,
}) {
  final now = DateTime(2026, 9, 27);
  return AgentRunDetailState(
    run:
        persistedRun ??
        AgentRun(
          id: 7,
          title: 'Research',
          query: 'Find the report.',
          runType: 'agent_orchestrator',
          status: AgentRunStatus.running,
          metadata: jsonEncode({
            if (sshTargetId != null || pageReadTask)
              agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
                AgentAutonomyMode.semiAutonomous,
              ).toJson(),
            'agentEgressApprovalPreview': {
              'scope': scope,
              if (pageReadTask) ...{
                'pageRead': true,
                'pageReadTaskScope': 'page-read.fixture',
              },
              'destination': sshTargetId ?? destination,
              'action': pageReadTask
                  ? 'v2_web_extract_url'
                  : sshTargetId == null
                  ? 'agent_fetch_url'
                  : 'agent_ssh_exec',
              'payload': sshTargetId == null
                  ? '{"url":"https://made-up.test/report"}'
                  : 'make test',
              'bytes': 38,
              'truncated': false,
              'targetId': ?sshTargetId,
              'urlProvenance': ?urlProvenance,
            },
          }),
          createdAt: now,
          updatedAt: now,
          localRevision: 0,
          pendingSync: false,
          isDeleted: false,
        ),
    status: AgentRunFeatureStatus.waitingForPermission,
    permissionState: AgentPermissionState.empty,
    querySummary: null,
    queryByteCount: 0,
    safeError: null,
    parentRunSyncId: null,
    continuationKind: null,
    continuationSummary: null,
    refinementSummary: null,
    continuationState: null,
    continuationTextByteCount: 0,
    copiedWorkspaceFileCount: 0,
    copiedSourceCount: 0,
  );
}

AgentPermissionRequest _request(String scope) => AgentPermissionRequest(
  category: AgentPermissionCategory.urlFetch,
  capabilityName: 'agent_fetch_url',
  requestedAt: DateTime(2026, 9, 27),
  scope: scope,
);

void main() {
  final scope = 'c' * 64;

  testWidgets('page approval uses human words and collapsed details', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final actions = _RecordingPermissionActions();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentRunPermissionActionsProvider.overrideWithValue(actions),
            agentRunDetailProvider(
              7,
            ).overrideWithValue(AsyncData(_detail(scope, pageReadTask: true))),
          ],
          child: Scaffold(
            body: SingleChildScrollView(
              child: AgentPermissionRequestRow(
                runId: 7,
                request: _request(scope),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Read a web page'), findsOneWidget);
      expect(find.text('made-up.test/report'), findsOneWidget);
      expect(
        find.text('Allow public page reads for this task'),
        findsOneWidget,
      );
      expect(find.textContaining('v2_'), findsNothing);
      expect(find.textContaining('{'), findsNothing);
      expect(find.textContaining('bytes'), findsNothing);
      expect(
        find.bySemanticsLabel(RegExp('Waiting for your confirmation')),
        findsWidgets,
      );
      await tester.tap(find.byKey(const ValueKey('agent.permission.details')));
      await tester.pump();
      expect(find.textContaining('v2_web_extract_url'), findsOneWidget);
      expect(find.textContaining('{'), findsOneWidget);
      expect(find.textContaining('bytes'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agent.permission.details')));
      await tester.pump();
      expect(find.textContaining('v2_'), findsNothing);
      await tester.tap(find.text('Allow public page reads for this task'));
      await tester.pump();
      expect(actions.allowed, 1);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'page approval button grants other pages through the real service',
    (tester) async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final service = AgentPermissionService(runs);
      final run = await runs.createRun(
        query: '',
        title: 'Read pages',
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            AgentAutonomyMode.semiAutonomous,
          ).toJson(),
        },
      );
      const page = AgentCapabilityDefinition(
        name: 'v2_web_extract_url',
        description: 'Read page',
        parameters: {},
        requiredPermissionCategory: AgentPermissionCategory.urlFetch,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
        egress: [AgentEgressField(argument: 'url', kind: AgentEgressKind.url)],
      );
      final check = service.check(
        run: run,
        capability: page,
        arguments: {'url': 'https://first.example/a'},
      );
      expect(check.needsConfirmation, true);
      final pending = await service.requestConfirmation(
        run: run,
        capability: page,
        category: check.category,
        scope: check.scope,
      );
      final request = AgentPermissionState.fromRunMetadata(
        runs.decodeMetadata(pending.metadata),
      ).pendingRequests.single;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentRunPermissionActionsProvider.overrideWithValue(
              AgentRunPermissionActions(service),
            ),
            agentRunDetailProvider(run.id).overrideWithValue(
              AsyncData(_detail(check.scope!, persistedRun: pending)),
            ),
          ],
          child: Scaffold(
            body: SingleChildScrollView(
              child: AgentPermissionRequestRow(runId: run.id, request: request),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Allow public page reads for this task'));
      await tester.pumpAndSettle();
      final granted = await runs.getRun(run.id);
      for (final url in [
        'https://second.example/b',
        'https://third.example/c',
      ]) {
        expect(
          service
              .check(run: granted, capability: page, arguments: {'url': url})
              .isAllowed,
          true,
        );
      }
    },
  );

  for (final brightness in Brightness.values) {
    for (final width in [360.0, 800.0, 1280.0]) {
      for (final accent in [const Color(0xffffcc00), const Color(0xff7300ff)]) {
        testWidgets(
          'page card keyboard and large text $brightness $width $accent',
          (tester) async {
            tester.view.physicalSize = Size(width, 1000);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);
            await tester.pumpWidget(
              createTestApp(
                theme: AppTheme.fromSeed(accent, brightness),
                overrides: [
                  agentRunDetailProvider(7).overrideWithValue(
                    AsyncData(_detail(scope, pageReadTask: true)),
                  ),
                ],
                child: MediaQuery(
                  data: const MediaQueryData(
                    textScaler: TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: Scaffold(
                    body: SingleChildScrollView(
                      child: AgentPermissionRequestRow(
                        runId: 7,
                        request: _request(scope),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump();
            expect(find.textContaining('v2_web_extract_url'), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  }

  for (final reduced in [false, true]) {
    testWidgets('approval persists and bursts when reduced=$reduced', (
      tester,
    ) async {
      final hostKey = GlobalKey<PixelFxHostState>();
      final actions = _RecordingPermissionActions();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: PixelFxHost(
              key: hostKey,
              child: createTestApp(
                overrides: [
                  agentRunPermissionActionsProvider.overrideWithValue(actions),
                  agentRunDetailProvider(
                    7,
                  ).overrideWithValue(AsyncData(_detail(scope))),
                ],
                child: Scaffold(
                  body: AgentPermissionRequestRow(
                    runId: 7,
                    request: _request(scope),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Allow this request for this task'));
      await tester.pump();
      expect(actions.allowed, 1);
      expect(hostKey.currentState!.debugParticleCount, reduced ? 0 : 18);
      expect(
        tester.widget<OpenCornerBox>(find.byType(OpenCornerBox)).hot,
        isFalse,
      );
      expect(find.text('Permission granted'), findsOneWidget);
      expect(find.text('Allow this request for this task'), findsNothing);
    });
  }

  testWidgets('an equal new request keeps its approval decision', (
    tester,
  ) async {
    final actions = _RecordingPermissionActions();
    var request = _request('docs.example');
    late StateSetter rebuild;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunPermissionActionsProvider.overrideWithValue(actions),
        ],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return AgentPermissionRequestRow(runId: 7, request: request);
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('Allow this request for this task'));
    await tester.pump();
    expect(find.text('Permission granted'), findsOneWidget);
    expect(
      tester.widget<Text>(find.text('Permission granted')).style?.color,
      tester.element(find.text('Permission granted')).chroma.success,
    );

    rebuild(() => request = _request('docs.example'));
    await tester.pump();
    expect(find.text('Permission granted'), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentPermissionAllowButtonPrefix}.url_fetch',
        ),
      ),
      findsNothing,
    );
    expect(actions.allowed, 1);
  });

  testWidgets('missing preview keeps Allow disabled and Deny actionable', (
    tester,
  ) async {
    final actions = _RecordingPermissionActions();
    final request = _request(scope);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunPermissionActionsProvider.overrideWithValue(actions),
          agentRunDetailProvider(7).overrideWithValue(const AsyncData(null)),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(runId: 7, request: request),
        ),
      ),
    );
    final allow = find.byKey(
      ValueKey(
        '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
        '${request.category.jsonName}',
      ),
    );
    final deny = find.byKey(
      ValueKey(
        '${ScenarioKeys.agentPermissionDenyButtonPrefix}.'
        '${request.category.jsonName}',
      ),
    );
    expect(tester.widget<ButtonStyleButton>(allow).onPressed, isNull);
    expect(tester.widget<ButtonStyleButton>(deny).onPressed, isNotNull);

    final chroma = tester.element(allow).chroma;
    final material = tester.widget<Material>(
      find.descendant(of: allow, matching: find.byType(Material)),
    );
    expect(material.color, Colors.transparent);
    expect(
      (material.shape! as OutlinedBorder).side,
      BorderSide(color: chroma.borderSubtle),
    );
    expect(material.textStyle!.color, chroma.textDisabled);

    await tester.tap(allow);
    await tester.pump();
    expect(actions.allowed, 0);
    expect(actions.denied, 0);
    await tester.tap(deny);
    await tester.pump();
    expect(actions.allowed, 0);
    expect(actions.denied, 1);
    expect(allow, findsNothing);
    expect(deny, findsNothing);
    expect(find.text('Permission denied'), findsOneWidget);
  });

  testWidgets('denying closes the legacy approval without a provider drift', (
    tester,
  ) async {
    final actions = _RecordingPermissionActions();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunPermissionActionsProvider.overrideWithValue(actions),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(
            runId: 7,
            request: _request('docs.example'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Deny'));
    await tester.pump();
    expect(actions.denied, 1);
    expect(actions.allowed, 0);
    expect(
      tester.widget<OpenCornerBox>(find.byType(OpenCornerBox)).hot,
      isFalse,
    );
    expect(find.text('Permission denied'), findsOneWidget);
  });

  testWidgets('a model-built URL approval says the agent wrote the address', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunDetailProvider(7).overrideWithValue(
            AsyncData(
              _detail(scope, urlProvenance: agentUrlProvenanceModelBuilt),
            ),
          ),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(runId: 7, request: _request(scope)),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('$_urlWritten made-up.test/report'), findsOneWidget);
  });

  Future<void> pumpModelBuilt(WidgetTester tester, String destination) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunDetailProvider(7).overrideWithValue(
            AsyncData(
              _detail(
                scope,
                urlProvenance: agentUrlProvenanceModelBuilt,
                destination: destination,
              ),
            ),
          ),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(runId: 7, request: _request(scope)),
        ),
      ),
    );
    await tester.pump();
  }

  // 1.5.156 phone check: the address appeared twice, both times encoded.
  testWidgets('a model-built address is shown once, readable', (tester) async {
    await pumpModelBuilt(
      tester,
      'https://en.wikipedia.org/wiki/File:Pelje%C5%A1ac_Bridge_1.jpg',
    );

    expect(
      find.text(
        '$_urlWritten en.wikipedia.org/wiki/File:Pelješac_Bridge_1.jpg',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('en.wikipedia.org'), findsOneWidget);
    expect(find.textContaining('%C5%A1'), findsNothing);
  });

  // Only multi-byte UTF-8 text is decoded. An escaped delimiter, a broken
  // sequence or an invisible/reordering character keeps its encoded form.
  for (final (destination, shown) in [
    ('https://made-up.test/a%2Fb%3Fc%20d', 'made-up.test/a%2Fb%3Fc%20d'),
    ('https://made-up.test/cut%C5', 'made-up.test/cut%C5'),
    ('https://made-up.test/lone%A1x', 'made-up.test/lone%A1x'),
    (
      'https://made-up.test/x%E2%80%AEgpj.exe',
      'made-up.test/x%E2%80%AEgpj.exe',
    ),
    ('https://made-up.test/zw%E2%80%8Bsp', 'made-up.test/zw%E2%80%8Bsp'),
    ('https://made-up.test/caf%C3%A9%2F', 'made-up.test/café%2F'),
  ]) {
    testWidgets('a model-built address shows $shown', (tester) async {
      await pumpModelBuilt(tester, destination);
      expect(find.text('$_urlWritten $shown'), findsOneWidget);
      expect(find.textContaining('made-up.test'), findsOneWidget);
    });
  }

  testWidgets('a plain URL approval shows the readable address once', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunDetailProvider(7).overrideWithValue(
            AsyncData(
              _detail(scope, destination: 'https://made-up.test/caf%C3%A9'),
            ),
          ),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(runId: 7, request: _request(scope)),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('made-up.test/café'), findsOneWidget);
    expect(find.text(_urlWritten), findsNothing);
  });

  testWidgets('a payload approval never claims a model-built address', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunDetailProvider(
            7,
          ).overrideWithValue(AsyncData(_detail(scope))),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(runId: 7, request: _request(scope)),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('made-up.test'), findsWidgets);
    expect(find.text(_urlWritten), findsNothing);
  });

  testWidgets('Permissions… opens the autonomy sheet for the run’s chat', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          agentRunDetailProvider(
            7,
          ).overrideWithValue(AsyncData(_detail(scope))),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(
            runId: 7,
            request: _request(scope),
            conversationId: conversation.id,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('agent.permission.openAutonomy.url_fetch')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent.autonomy.sheet')), findsOneWidget);
    expect(find.text('This chat: Semi-autonomous'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
    );
    await tester.pumpAndSettle();
    final stored = (await db.select(db.conversations).get()).singleWhere(
      (row) => row.id == conversation.id,
    );
    expect(jsonDecode(stored.agentSettings!)['autonomy'], 'ask_every_time');
    expect(find.text('This chat: Ask every time'), findsOneWidget);
  });

  testWidgets('SSH approval offers chat trust in semi-autonomous mode', (
    tester,
  ) async {
    final sshRequest = AgentPermissionRequest(
      category: AgentPermissionCategory.sshAccess,
      capabilityName: 'agent_ssh_exec',
      requestedAt: DateTime(2026, 9, 27),
      scope: scope,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentRunDetailProvider(7).overrideWithValue(
            AsyncData(_detail(scope, sshTargetId: 'target-1')),
          ),
          agentSshApprovalTargetProvider((
            42,
            'target-1',
          )).overrideWith((ref) async => (label: 'My PC', username: 'marko')),
        ],
        child: Scaffold(
          body: AgentPermissionRequestRow(
            runId: 7,
            request: sshRequest,
            conversationId: 42,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Runs on your PC'), findsOneWidget);
    expect(find.textContaining('marko'), findsOneWidget);
    expect(find.text('Allow on My PC for this chat'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('agent.permission.ssh.allowForChat')),
      findsOneWidget,
    );
    expect(find.text('Deny'), findsOneWidget);
  });
}
