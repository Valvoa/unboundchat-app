// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('permission ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final scope = 'a' * 64;
        final now = DateTime(2026, 9, 24);
        final detail = AgentRunDetailState(
          run: AgentRun(
            id: 41,
            title: 'Send a report',
            query: 'Send the reviewed report.',
            runType: 'agent_orchestrator',
            status: AgentRunStatus.running,
            metadata: jsonEncode({
              agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
                AgentAutonomyMode.semiAutonomous,
              ).toJson(),
              'agentEgressApprovalPreview': {
                'pageRead': true,
                'pageReadTaskScope': 'page-read.fixture',
                'scope': scope,
                'destination': 'https://example.com/reports',
                'action': 'v2_web_extract_url',
                'payload': 'Weekly report\nAll checks passed.',
                'bytes': 32,
                'truncated': false,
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
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            agentRunDetailProvider(41).overrideWithValue(AsyncData(detail)),
          ],
          home: Scaffold(
            body: SingleChildScrollView(
              child: RepaintBoundary(
                key: const ValueKey('permission-golden'),
                child: Column(
                  children: [
                    for (final target in ['docs.example', scope])
                      AgentPermissionRequestRow(
                        runId: 41,
                        request: AgentPermissionRequest(
                          category: AgentPermissionCategory.urlFetch,
                          capabilityName: 'agent_fetch_url',
                          requestedAt: now,
                          scope: target,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
        expect(find.text('docs.example'), findsOneWidget);
        expect(find.text('Allow this request for this task'), findsOneWidget);
        expect(
          find.text('Allow public page reads for this task'),
          findsOneWidget,
        );
        expect(find.text('Read a web page'), findsOneWidget);
        expect(find.text('Permissions…'), findsNWidgets(2));
        // A payload approval never claims the agent wrote an address; that
        // line belongs to model-built URL approvals only.
        expect(
          find.text('The agent wants to open this address it wrote itself:'),
          findsNothing,
        );
        expect(find.textContaining('Weekly report'), findsNothing);
        expect(find.text('Details'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const ValueKey('permission-golden')),
          matchesGoldenFile(
            'goldens/agent_permission_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
