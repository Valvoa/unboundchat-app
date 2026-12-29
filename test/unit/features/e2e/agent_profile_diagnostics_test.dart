// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/verified_engine_snapshot_diagnostics.dart';

import '../../../helpers/silent_error_log_capture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'different chats for one agent do not turn rebuilds into transitions',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final retainedId = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'private-canary',
              agentSettings: Value(
                jsonEncode({
                  'verifiedEngine': {
                    'engineKind': 'hermes',
                    'verifiedAt': '2026-10-31T00:00:00Z',
                  },
                }),
              ),
            ),
          );
      final missingId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'private-canary'));
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          cachedAgentProfilesProvider.overrideWithValue({}),
        ],
      );
      addTearDown(container.dispose);
      final providers = [
        conversationAgentProfileProvider((retainedId, 'agent0000000000001')),
        conversationAgentProfileProvider((missingId, 'agent0000000000001')),
      ];
      for (final provider in providers) {
        final listener = container.listen(provider, (_, _) {});
        addTearDown(listener.close);
        await container.read(provider.future);
      }
      for (var poll = 0; poll < 3; poll++) {
        for (final provider in providers) {
          container.invalidate(provider);
          await container.read(provider.future);
        }
      }
      expect(
        capture.lines.where((line) => line.contains('reason=missing_snapshot')),
        hasLength(1),
      );
      expect(
        capture.lines.where(
          (line) => line.contains('reason=retained_snapshot'),
        ),
        hasLength(1),
      );
      expect(capture.lines.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'fallback reminders are bounded and retained engine transitions report',
    () async {
      var now = DateTime.utc(2026, 10, 31);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final id = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'private-canary'));
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          cachedAgentProfilesProvider.overrideWithValue({}),
          engineSnapshotDiagnosticsProvider.overrideWithValue(
            EngineSnapshotDiagnostics(now: () => now),
          ),
        ],
      );
      addTearDown(container.dispose);
      final provider = conversationAgentProfileProvider((
        id,
        'agent0000000000001',
      ));
      final listener = container.listen(provider, (_, _) {});
      addTearDown(listener.close);
      await container.read(provider.future);
      now = now.add(const Duration(hours: 5, minutes: 59));
      container.invalidate(provider);
      await container.read(provider.future);
      expect(
        capture.lines.where((line) => line.contains('reason=missing_snapshot')),
        hasLength(1),
      );
      now = now.add(const Duration(minutes: 1));
      container.invalidate(provider);
      await container.read(provider.future);
      expect(
        capture.lines.where((line) => line.contains('reason=missing_snapshot')),
        hasLength(2),
      );
      for (final engine in [AgentEngineKind.openclaw, AgentEngineKind.hermes]) {
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(id))).write(
          ConversationsCompanion(
            agentSettings: Value(
              jsonEncode({
                'verifiedEngine': {
                  'engineKind': engine.name,
                  'verifiedAt': now.toIso8601String(),
                },
              }),
            ),
          ),
        );
        await pumpEventQueue();
        expect(container.read(provider).requireValue.engine, engine);
      }
      expect(
        capture.lines.where(
          (line) => line.contains('reason=retained_snapshot'),
        ),
        hasLength(2),
      );
      await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
        const ConversationsCompanion(agentSettings: Value(null)),
      );
      await pumpEventQueue();
      expect(
        capture.lines.where((line) => line.contains('reason=missing_snapshot')),
        hasLength(3),
      );
      expect(capture.lines.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'missing engine reports once per agent across rebuilds and chats',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          cachedAgentProfilesProvider.overrideWithValue({}),
        ],
      );
      addTearDown(container.dispose);
      final first = conversationAgentProfileProvider((1, 'agent0000000000001'));
      final sub = container.listen(first, (_, _) {});
      addTearDown(sub.close);
      expect(
        (await container.read(first.future)).engine,
        AgentEngineKind.hermes,
      );
      for (var i = 0; i < 5; i++) {
        container.invalidate(first);
        await container.read(first.future);
      }
      for (final key in [
        (2, 'agent0000000000001'),
        (3, 'agent0000000000002'),
      ]) {
        final provider = conversationAgentProfileProvider(key);
        final listener = container.listen(provider, (_, _) {});
        addTearDown(listener.close);
        await container.read(provider.future);
      }
      expect(
        capture.lines.where(
          (line) => line.contains('errorCode=agent_engine_snapshot_missing'),
        ),
        hasLength(2),
      );
      expect(capture.lines.join(), contains('errorRuntimeType=StateError'));

      container.updateOverrides([
        databaseProvider.overrideWithValue(db),
        cachedAgentProfilesProvider.overrideWithValue({
          'agent0000000000001': AgentProfile.hermesDefaults,
        }),
      ]);
      await container.read(first.future);
      expect(capture.lines.join(), contains('reason=live_profile'));
      container.updateOverrides([
        databaseProvider.overrideWithValue(db),
        cachedAgentProfilesProvider.overrideWithValue({}),
      ]);
      await container.read(first.future);
      expect(
        capture.lines.where(
          (line) => line.contains('errorCode=agent_engine_snapshot_missing'),
        ),
        hasLength(3),
      );
    },
  );
}
