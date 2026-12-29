// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_run_detail.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_activity_test_support.dart';

void main() {
  if (Platform.environment['UNBOUND_CAPTURE_CHILD_APPROVAL'] == '1') {
    setUpAll(loadDesignGoldenFonts);
  }
  setUp(initTestPreferences);
  _additionalChildPermissionTests();

  testWidgets('parent chat exposes approval of its active delegated child', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    final conversationId = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(title: 'Research approval control'),
        );
    final parent = await repository.createRun(
      query: 'Inspect the supplied documents.',
      title: 'Research',
      conversationId: conversationId,
      runType: 'agent_v2',
      metadata: {'agentRuntimeVersion': 2},
    );
    await repository.updateRun(id: parent.id, status: AgentRunStatus.running);
    final pending =
        agentPermissionStateForAutonomy(
          AgentAutonomyMode.askEveryTime,
        ).requestConfirmation(
          category: AgentPermissionCategory.codeExecution,
          capabilityName: 'v2_execute_code',
          requestedAt: DateTime.now(),
        );
    expect(pending.pendingRequests, hasLength(1));
    final child = await repository.createRun(
      query: 'Delegated task',
      title: 'Delegated task',
      parentRunId: parent.id,
      conversationId: conversationId,
      runType: 'agent_v2_child',
      metadata: {
        'agentRuntimeVersion': 2,
        agentPermissionsMetadataKey: pending.toJson(),
      },
    );
    await repository.updateRun(id: child.id, status: AgentRunStatus.running);
    final savedParent = await repository.getRun(parent.id);
    final state = AgentRunTimelineState.fromRun(
      syncId: savedParent.syncId!,
      run: savedParent,
      steps: const [],
      permissionState: AgentPermissionState.empty,
      metadata: repository.decodeMetadata(savedParent.metadata),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ..._realPermissionOverrides(repository),
          agentRunRepositoryProvider.overrideWithValue(repository),
          sessionRunMessagesProvider((
            conversationId: conversationId,
            runId: parent.id,
          )).overrideWithValue(const AsyncData([])),
          runtimeTurnStateProvider(conversationId).overrideWithValue(
            AsyncData(
              RuntimeTurnState(
                conversationId: conversationId,
                runId: parent.id,
                active: true,
              ),
            ),
          ),
        ],
        child: Scaffold(
          body: SingleChildScrollView(
            child: RuntimeActivitySection(state: state),
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(tester.takeException(), isNull);
    expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
    final row = tester.widget<AgentPermissionRequestRow>(
      find.byType(AgentPermissionRequestRow),
    );
    expect(row.runId, child.id);
    await tester.tap(find.text('Allow this request for this task'));
    await tester.pump(const Duration(milliseconds: 1));
    final savedChild = await repository.getRun(child.id);
    final childPermissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(savedChild.metadata),
    );
    expect(childPermissions.pendingRequests, isEmpty);
    expect((await repository.getRun(parent.id)).metadata, savedParent.metadata);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

class _ChildFixture {
  _ChildFixture(this.db, this.repository, this.parent, this.overrides);
  final AppDatabase db;
  final AgentRunRepository repository;
  final AgentRun parent;
  final List<Override> overrides;

  static Future<_ChildFixture> create() async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    final conversationId = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(title: 'Child permission isolation'),
        );
    final parent = await repository.createRun(
      query: 'Inspect supplied sources',
      title: 'Research',
      conversationId: conversationId,
      runType: 'agent_v2',
      metadata: {'agentRuntimeVersion': 2},
    );
    await repository.updateRun(id: parent.id, status: AgentRunStatus.running);
    return _ChildFixture(
      db,
      repository,
      await repository.getRun(parent.id),
      overrides,
    );
  }

  Future<AgentRun> child({
    String title = 'Delegated task',
    AgentRunStatus status = AgentRunStatus.running,
    int? parentId,
    int? conversationId,
    bool expired = false,
    bool malformed = false,
  }) async {
    final pending =
        agentPermissionStateForAutonomy(
          AgentAutonomyMode.askEveryTime,
        ).requestConfirmation(
          category: AgentPermissionCategory.codeExecution,
          capabilityName: 'v2_execute_code',
          requestedAt: DateTime.now().subtract(
            expired ? const Duration(days: 1) : Duration.zero,
          ),
        );
    final child = await repository.createRun(
      query: 'Delegated task',
      title: title,
      parentRunId: parentId ?? parent.id,
      conversationId: conversationId ?? parent.conversationId,
      runType: 'agent_v2_child',
      metadata: {
        'agentRuntimeVersion': 2,
        agentPermissionsMetadataKey: pending.toJson(),
      },
    );
    await repository.updateRun(id: child.id, status: status);
    if (malformed) {
      await (db.update(db.agentRuns)..where((row) => row.id.equals(child.id)))
          .write(const AgentRunsCompanion(metadata: Value('{')));
    }
    return repository.getRun(child.id);
  }

  Future<void> mount(
    WidgetTester tester, {
    AgentRun? selectedRun,
    bool detail = false,
    bool dark = false,
    double textScale = 1,
    bool reducedMotion = false,
  }) async {
    final current = await repository.getRun(selectedRun?.id ?? parent.id);
    final state = AgentRunTimelineState.fromRun(
      syncId: current.syncId!,
      run: current,
      steps: const [],
      permissionState: AgentPermissionState.fromRunMetadata(
        repository.decodeMetadata(current.metadata),
      ),
      metadata: repository.decodeMetadata(current.metadata),
    );
    await tester.pumpWidget(
      createTestApp(
        theme: dark ? AppTheme.dark : AppTheme.light,
        overrides: [
          ...overrides,
          ..._realPermissionOverrides(repository),
          agentRunRepositoryProvider.overrideWithValue(repository),
          if (selectedRun == null)
            agentRunTimelineProvider(
              current.syncId!,
            ).overrideWithValue(AsyncData(state)),
          sessionRunMessagesProvider((
            conversationId: current.conversationId!,
            runId: current.id,
          )).overrideWithValue(const AsyncData([])),
          runtimeTurnStateProvider(parent.conversationId!).overrideWithValue(
            AsyncData(
              RuntimeTurnState(
                conversationId: parent.conversationId!,
                runId: parent.id,
                active: current.status == AgentRunStatus.running,
              ),
            ),
          ),
        ],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(textScale),
              disableAnimations: reducedMotion,
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                child: RepaintBoundary(
                  key: const ValueKey('child-permission-visual'),
                  child: ColoredBox(
                    color: context.chroma.canvas,
                    child: detail
                        ? RuntimeRunDetailBody(runSyncId: current.syncId!)
                        : RuntimeActivitySection(state: state),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(tester.takeException(), isNull);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }
}

void _additionalChildPermissionTests() {
  for (final detail in [false, true]) {
    testWidgets('direct child view has exact decision path detail=$detail', (
      tester,
    ) async {
      final f = await _ChildFixture.create();
      final child = await f.child();
      await f.mount(tester, selectedRun: child, detail: detail);
      try {
        final row = tester.widget<AgentPermissionRequestRow>(
          find.byType(AgentPermissionRequestRow),
        );
        expect(row.runId, child.id);
        expect(row.onDecision, isNotNull);
        await tester.tap(find.text('Allow this request for this task'));
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 30));
        }
        final stored = await f.repository.getRun(child.id);
        expect(
          AgentPermissionState.fromRunMetadata(
            f.repository.decodeMetadata(stored.metadata),
          ).grants,
          contains(AgentPermissionCategory.codeExecution),
        );
        expect(
          (await f.repository.getRun(f.parent.id)).metadata,
          f.parent.metadata,
        );
      } finally {
        await f.unmount(tester);
        // SQLite close must finish on the real event loop before the widget
        // clock checks timers; awaiting it on the fake clock can strand teardown.
        var closed = false;
        await tester.runAsync(() async {
          await f.db.close();
          closed = true;
        });
        expect(closed, isTrue, reason: 'real timeline database owner retired');
      }
    });
  }

  testWidgets('keyboard approval acts on the exact child', (tester) async {
    final f = await _ChildFixture.create();
    final child = await f.child();
    await f.mount(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 1));
    final permissions = AgentPermissionState.fromRunMetadata(
      f.repository.decodeMetadata(
        (await f.repository.getRun(child.id)).metadata,
      ),
    );
    expect(permissions.pendingRequests, isEmpty);
    expect(permissions.grants, contains(AgentPermissionCategory.codeExecution));
    expect(
      (await f.repository.getRun(f.parent.id)).metadata,
      f.parent.metadata,
    );
    await f.unmount(tester);
  });
  testWidgets('delegated SSH approval cannot grant trust for the whole chat', (
    tester,
  ) async {
    final f = await _ChildFixture.create();
    final child = await f.child();
    final scope = List.filled(64, 'a').join();
    final pending =
        agentPermissionStateForAutonomy(
          AgentAutonomyMode.semiAutonomous,
        ).requestConfirmation(
          category: AgentPermissionCategory.sshAccess,
          capabilityName: 'v2_ssh_execute',
          requestedAt: DateTime.now(),
          scope: scope,
        );
    expect(pending.pendingRequests, hasLength(1));
    await f.repository.updateRun(
      id: child.id,
      metadata: {
        'agentRuntimeVersion': 2,
        agentPermissionsMetadataKey: pending.toJson(),
        'agentEgressApprovalPreview': {
          'scope': scope,
          'targetId': 'fixture-target',
          'destination': 'fixture.example.invalid',
          'action': 'ssh',
          'payload': 'printf fixture',
          'bytes': 14,
          'truncated': false,
        },
      },
    );
    final targetOverride =
        agentSshApprovalTargetProvider((
          f.parent.conversationId!,
          'fixture-target',
        )).overrideWithValue(
          const AsyncData((label: 'Diagnostic target', username: 'fixture')),
        );
    final savedMetadata = (await f.repository.getRun(child.id)).metadata;
    f.overrides.add(targetOverride);
    // Positive control: the existing general row qualifies chat trust when
    // all real preview fields and granted target metadata are present.
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...f.overrides,
          ..._realPermissionOverrides(f.repository),
          agentRunRepositoryProvider.overrideWithValue(f.repository),
        ],
        child: Scaffold(
          body: SingleChildScrollView(
            child: AgentPermissionRequestRow(
              runId: child.id,
              conversationId: child.conversationId,
              request: pending.pendingRequests.single,
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(
      find.byKey(const ValueKey('agent.permission.ssh.allowForChat')),
      findsOneWidget,
    );
    await f.unmount(tester);
    await f.mount(tester);
    expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
    expect(
      find.byKey(const ValueKey('agent.permission.ssh.allowForChat')),
      findsNothing,
    );
    expect((await f.repository.getRun(child.id)).metadata, savedMetadata);
    await f.unmount(tester);
  });

  testWidgets(
    'child denial changes only selected child and preserves sibling and parent',
    (tester) async {
      final f = await _ChildFixture.create();
      final selected = await f.child();
      final sibling = await f.child();
      final parentBefore = (await f.repository.getRun(f.parent.id)).metadata;
      await f.mount(tester);
      expect(find.byType(AgentPermissionRequestRow), findsNWidgets(2));
      final selectedRow = find.byWidgetPredicate(
        (w) => w is AgentPermissionRequestRow && w.runId == selected.id,
      );
      final deny = find.descendant(
        of: selectedRow,
        matching: find.text('Deny'),
      );
      await tester.ensureVisible(deny);
      await tester.tap(deny);
      await tester.pump(const Duration(milliseconds: 1));
      final denied = AgentPermissionState.fromRunMetadata(
        f.repository.decodeMetadata(
          (await f.repository.getRun(selected.id)).metadata,
        ),
      );
      expect(
        denied.decisionFor(AgentPermissionCategory.codeExecution),
        AgentPermissionDecision.deny,
      );
      expect(denied.pendingRequests, isEmpty);
      expect(
        (await f.repository.getRun(sibling.id)).metadata,
        sibling.metadata,
      );
      expect((await f.repository.getRun(f.parent.id)).metadata, parentBefore);
      await f.unmount(tester);
    },
  );

  for (final excluded in [
    'cancelled',
    'completed',
    'foreign_parent',
    'foreign_conversation',
    'expired',
    'malformed',
  ]) {
    testWidgets('root excludes $excluded child approval', (tester) async {
      final f = await _ChildFixture.create();
      int? foreignConversation;
      if (excluded == 'foreign_conversation') {
        foreignConversation = await f.db
            .into(f.db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Other conversation'));
      }
      AgentRun? other;
      if (excluded == 'foreign_parent') {
        other = await f.repository.createRun(
          query: 'Other',
          title: 'Other',
          runType: 'agent_v2',
          conversationId: f.parent.conversationId,
        );
      }
      await f.child(
        status: excluded == 'cancelled'
            ? AgentRunStatus.cancelled
            : excluded == 'completed'
            ? AgentRunStatus.completed
            : AgentRunStatus.running,
        parentId: other?.id,
        conversationId: foreignConversation,
        expired: excluded == 'expired',
        malformed: excluded == 'malformed',
      );
      await f.mount(tester);
      expect(find.byType(AgentPermissionRequestRow), findsNothing);
      await f.unmount(tester);
    });
  }

  testWidgets(
    'terminal parent hides active child controls without granting child',
    (tester) async {
      final f = await _ChildFixture.create();
      final child = await f.child();
      await f.mount(tester);
      expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
      await f.repository.updateRun(
        id: f.parent.id,
        status: AgentRunStatus.cancelled,
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(find.byType(AgentPermissionRequestRow), findsNothing);
      expect((await f.repository.getRun(child.id)).metadata, child.metadata);
      await f.unmount(tester);
    },
  );

  testWidgets('root detail exposes exact child action identity', (
    tester,
  ) async {
    final f = await _ChildFixture.create();
    final child = await f.child();
    await f.mount(tester, detail: true);
    expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
    expect(
      tester
          .widget<AgentPermissionRequestRow>(
            find.byType(AgentPermissionRequestRow),
          )
          .runId,
      child.id,
    );
    await f.unmount(tester);
  });

  testWidgets('switching account refuses displayed child approval', (
    tester,
  ) async {
    final f = await _ChildFixture.create();
    final child = await f.child();
    await f.mount(tester);
    final element = tester.element(find.byType(AgentPermissionRequestRow));
    final container = ProviderScope.containerOf(element, listen: false);
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    await tester.tap(find.text('Allow this request for this task'));
    await tester.pump(const Duration(milliseconds: 1));
    expect((await f.repository.getRun(child.id)).metadata, child.metadata);
    expect(
      AgentPermissionState.fromRunMetadata(
        f.repository.decodeMetadata(
          (await f.repository.getRun(child.id)).metadata,
        ),
      ).pendingRequests,
      hasLength(1),
    );
    expect(tester.takeException(), isNull);
    await f.unmount(tester);
  });

  testWidgets(
    'account identity change during child decision prevents transaction',
    (tester) async {
      final f = await _ChildFixture.create();
      final child = await f.child();
      await f.mount(tester);
      final row = tester.widget<AgentPermissionRequestRow>(
        find.byType(AgentPermissionRequestRow),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AgentPermissionRequestRow)),
        listen: false,
      );
      final decision = container
          .read(agentRunPermissionActionsProvider)
          .resolveDelegatedRequest(
            runId: child.id,
            parentRunId: f.parent.id,
            request: row.request,
            allow: true,
          );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(
            LocalDataIdentity.authenticated('synthetic-test-account'),
          );
      expect(await decision, isFalse);
      expect((await f.repository.getRun(child.id)).metadata, child.metadata);
      expect(
        (await f.repository.getRun(f.parent.id)).metadata,
        f.parent.metadata,
      );
      await f.unmount(tester);
    },
  );

  for (final layout in [
    (width: 390.0, dark: false),
    (width: 390.0, dark: true),
    (width: 820.0, dark: false),
    (width: 820.0, dark: true),
    (width: 1200.0, dark: false),
    (width: 1200.0, dark: true),
  ]) {
    testWidgets(
      'child approval accessible width${layout.width} dark${layout.dark}',
      (tester) async {
        tester.view.physicalSize = Size(layout.width, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final semantics = tester.ensureSemantics();
        try {
          final f = await _ChildFixture.create();
          final child = await f.child(
            title:
                'Compare methodology and limitations across all supplied '
                'country inventory revisions and verify their source evidence',
          );
          await f.mount(
            tester,
            dark: layout.dark,
            textScale: 1.5,
            reducedMotion: true,
          );
          expect(find.byType(AgentPermissionRequestRow), findsOneWidget);
          expect(
            tester
                .widget<AgentPermissionRequestRow>(
                  find.byType(AgentPermissionRequestRow),
                )
                .runId,
            child.id,
          );
          expect(
            find.bySemanticsLabel('Allow this request for this task'),
            findsWidgets,
          );
          expect(find.bySemanticsLabel('Deny'), findsWidgets);
          if (Platform.environment['UNBOUND_CAPTURE_CHILD_APPROVAL'] == '1') {
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(const ValueKey('child-permission-visual')),
            );
            await tester.runAsync(() async {
              final rendered = await boundary.toImage();
              final bytes = await rendered.toByteData(
                format: ui.ImageByteFormat.png,
              );
              rendered.dispose();
              final file = File(
                'build/reports/child-permission84-visual-v4-'
                '${layout.width.toInt()}-${layout.dark ? 'dark' : 'light'}.png',
              );
              await file.parent.create(recursive: true);
              await file.writeAsBytes(bytes!.buffer.asUint8List());
            });
          }
          expect(tester.takeException(), isNull);
          await f.unmount(tester);
        } finally {
          semantics.dispose();
        }
      },
    );
  }
}

List<Override> _realPermissionOverrides(AgentRunRepository repository) {
  final overrides = runtimeActivityOverrides(rows: const []);
  // The support helper's final slot is its permission action override.
  // Replace it so these real SQLite actions retain the actual scoped Ref.
  overrides[overrides.length - 1] = agentRunPermissionActionsProvider
      .overrideWith(
        (ref) =>
            AgentRunPermissionActions(AgentPermissionService(repository), ref),
      );
  return overrides;
}
