// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/export/agent_log_export.dart';
import 'package:unboundchat/services/export/agent_log_export_source.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  test('U19 full export respects the real workspace listing limit', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final files = _ExistingSpillDirectory(
      db,
      WorkspaceStoragePaths(Directory('build/l5-export-unused')),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    final source = AgentLogExportSource(db, _Reader(), () async => files);
    // A valid empty spill directory must not be an export preparation error.
    await expectLater(
      source.spills({
        '_conversationId': 1,
        '_wholeChat': true,
        'runs': <Object?>[],
      }),
      completes,
    );
  });

  for (final total in [5000, 5002]) {
    test('U19 export discloses overflow for $total saved results', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Private chat title'));
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          for (var index = 0; index < total; index++)
            WorkspaceFilesCompanion.insert(
              fileUuid:
                  '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
              scope: 'chat',
              conversationId: Value(chat),
              path: '.tool_results/${index.toString().padLeft(5, '0')}.txt',
              name: '$index.txt',
              kind: 'document',
              sizeBytes: 1,
              storagePath: 'unused',
              origin: 'agent',
            ),
        ]),
      );
      final files = _ExistingSpillDirectory(
        db,
        WorkspaceStoragePaths(Directory('build/l5-export-unused')),
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      );
      final logs = <String>[];
      final previousPrint = debugPrint;
      debugPrint = (String? line, {int? wrapWidth}) {
        if (line != null) logs.add(line);
      };
      addTearDown(() => debugPrint = previousPrint);
      final snapshot = <String, Object?>{
        '_conversationId': chat,
        '_wholeChat': true,
        'includeFullContent': true,
        'runs': <Object?>[],
      };
      final spills = await AgentLogExportSource(
        db,
        _Reader(),
        () async => files,
      ).spills(snapshot);
      expect(spills, hasLength(5000));
      snapshot['spills'] = spills;
      final archive = ZipDecoder().decodeBytes(buildAgentLogZip(snapshot));
      final manifest =
          jsonDecode(
                utf8.decode(
                  archive.findFile('manifest.json')!.content as List<int>,
                ),
              )
              as Map;
      expect(manifest['spilledResults'], hasLength(5000));
      final exportedLog = AppLogger.projectSupportLogMetadata(logs.join('\n'));
      final warnings = exportedLog
          .split('\n')
          .where((line) => line.contains('event=agent.log_export.degraded'));
      if (total > 5000) {
        expect(
          manifest['knownGaps'],
          contains(
            'Spill listing capped at 5000 entries; 5000 saved results included. '
            'Additional saved results may be omitted.',
          ),
        );
        expect(warnings, hasLength(1));
        expect(warnings.single, contains('phase=spill_listing'));
        expect(warnings.single, contains('includedCount=5000'));
        expect(warnings.single, contains('errorCode=workspace_too_large'));
        expect(warnings.single, contains('errorRuntimeType='));
      } else {
        expect(
          '${manifest['knownGaps']}',
          isNot(contains('Spill listing capped')),
        );
        expect(warnings, isEmpty);
      }
      expect(logs.join(), isNot(contains('Private chat title')));
      expect(logs.join(), isNot(contains('private saved output')));
    });
  }
}

final class _ExistingSpillDirectory extends DriftWorkspaceFileStore {
  _ExistingSpillDirectory(
    super.db,
    super.storage, {
    required super.legacyProjects,
  });

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => WorkspaceEntry(
    fileUuid: '',
    path: path,
    kind: WorkspaceEntryKind.directory,
    sizeBytes: 0,
    revision: 0,
    updatedAt: DateTime.utc(2026, 10, 24),
  );

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async => Uint8List.fromList(utf8.encode('private saved output'));
}

final class _Reader extends Fake implements AgentTraceReader {}
