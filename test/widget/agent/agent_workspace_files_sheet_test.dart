// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_workspace_files_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_workspace_files_sheet.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('renders empty state with add action', (tester) async {
    final fake = _FakeWorkspaceActions(const []);
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentWorkspaceFilesSheet)),
      findsOneWidget,
    );
    expect(find.text('No workspace files'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentWorkspaceFilesAddButton)),
      findsOneWidget,
    );
  });

  testWidgets('uploads and lists safe metadata', (tester) async {
    final fake = _FakeWorkspaceActions(
      const [],
      uploadEntry: _entry(
        id: 1,
        fileName: 'secret.csv',
        kind: AgentWorkspaceFileKind.data,
        mimeType: 'text/csv',
        status: AgentWorkspaceExtractionStatus.extracted,
        hasPreview: true,
      ),
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentWorkspaceFilesAddButton)),
    );
    await _pumpUntil(tester, find.text('secret.csv'));

    expect(find.text('secret.csv'), findsOneWidget);
    expect(find.textContaining('Data'), findsOneWidget);
    expect(find.textContaining('MIME text/csv'), findsOneWidget);
    expect(find.textContaining('Size'), findsOneWidget);
    expect(find.textContaining('Added'), findsOneWidget);
    expect(find.text('Extracted'), findsOneWidget);
    expect(find.textContaining(r'C:\Users'), findsNothing);
  });

  testWidgets('shows failed extraction state without blocking actions', (
    tester,
  ) async {
    final fake = _FakeWorkspaceActions([
      _entry(
        id: 7,
        fileName: 'broken.docx',
        status: AgentWorkspaceExtractionStatus.failed,
        hasPreview: false,
      ),
    ]);
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);

    expect(find.text('broken.docx'), findsOneWidget);
    expect(find.text('Extraction failed'), findsOneWidget);
    expect(find.textContaining(r'C:\Users'), findsNothing);
    final previewButton = tester.widget<IconButton>(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentWorkspaceFilePreviewPrefix}.7'),
      ),
    );
    expect(previewButton.onPressed, isNull);
    expect(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentWorkspaceFileDeletePrefix}.7'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('preview sheet shows truncated local-workspace preview safely', (
    tester,
  ) async {
    final fake = _FakeWorkspaceActions(
      [
        _entry(
          id: 2,
          fileName: 'notes.txt',
          status: AgentWorkspaceExtractionStatus.extracted,
          hasPreview: true,
        ),
      ],
      previews: const {
        2: AgentWorkspaceFilePreview(
          fileName: 'notes.txt',
          status: AgentWorkspaceExtractionStatus.extracted,
          text: 'Alpha [local path] xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
          isTruncated: true,
        ),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentWorkspaceFilePreviewPrefix}.2'),
      ),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentWorkspaceFilePreviewSheet)),
      findsOneWidget,
    );
    expect(find.text('Local workspace copy'), findsOneWidget);
    expect(find.text('Preview truncated'), findsOneWidget);
    expect(find.textContaining('[local path]'), findsOneWidget);
    expect(find.textContaining(r'C:\Users'), findsNothing);
  });

  testWidgets('remove action has semantics and removes row reactively', (
    tester,
  ) async {
    final fake = _FakeWorkspaceActions([_entry(id: 3, fileName: 'notes.txt')]);
    addTearDown(fake.dispose);
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);

    expect(find.bySemanticsLabel('Remove notes.txt'), findsOneWidget);
    await tester.tap(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentWorkspaceFileDeletePrefix}.3'),
      ),
    );
    await _pumpFrames(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await _pumpUntil(tester, find.text('notes.txt'), exists: false);
    expect(find.text('notes.txt'), findsNothing);

    expect(fake.deletedIds, contains(3));
    semantics.dispose();
  });

  testWidgets('read-only mode hides add and remove actions', (tester) async {
    final fake = _FakeWorkspaceActions([_entry(id: 5, fileName: 'notes.txt')]);
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake, readOnly: true));
    await _pumpFrames(tester);

    expect(find.text('notes.txt'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentWorkspaceFilesAddButton)),
      findsNothing,
    );
    expect(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentWorkspaceFileDeletePrefix}.5'),
      ),
      findsNothing,
    );
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('workspace files ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final fake = _FakeWorkspaceActions([
          _entry(id: 1, fileName: 'listings.json'),
          _entry(id: 2, fileName: 'notes.md'),
          _entry(id: 3, fileName: 'flat-shortlist.xlsx'),
        ]);
        addTearDown(fake.dispose);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            agentWorkspaceFileEntriesProvider(1).overrideWithValue(
              AsyncData([
                _entry(id: 1, fileName: 'listings.json'),
                _entry(id: 2, fileName: 'notes.md'),
                _entry(id: 3, fileName: 'flat-shortlist.xlsx'),
              ]),
            ),
            agentWorkspaceFilesControllerProvider.overrideWithValue(fake),
          ],
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: formFactor.isDesktop ? 600 : 412,
                child: RepaintBoundary(
                  key: const ValueKey('workspace-files-golden'),
                  child: Builder(
                    builder: (context) => Material(
                      color: context.chroma.surface,
                      child: AgentWorkspaceFilesSheet(run: _run()),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('listings.json'), findsOneWidget);
        await expectLater(
          find.byKey(const ValueKey('workspace-files-golden')),
          matchesGoldenFile(
            'goldens/workspace_files_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}

Widget _app(_FakeWorkspaceActions fake, {bool readOnly = false}) {
  return createTestApp(
    overrides: _overrides(fake),
    child: Scaffold(
      body: AgentWorkspaceFilesSheet(run: _run(), readOnly: readOnly),
    ),
  );
}

List<Override> _overrides(_FakeWorkspaceActions fake) {
  return [
    agentWorkspaceFileEntriesProvider.overrideWith((_, _) => fake.watch()),
    agentWorkspaceFilesControllerProvider.overrideWithValue(fake),
  ];
}

AgentRun _run() {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRun(
    id: 1,
    title: 'Run',
    query: 'query',
    runType: 'agent_orchestrator',
    status: AgentRunStatus.running,
    createdAt: now,
    updatedAt: now,
    syncId: 'run-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentWorkspaceFileEntry _entry({
  required int id,
  String fileName = 'file.txt',
  AgentWorkspaceFileKind kind = AgentWorkspaceFileKind.document,
  String? mimeType = 'text/plain',
  int fileSize = 2048,
  AgentWorkspaceExtractionStatus status =
      AgentWorkspaceExtractionStatus.extracted,
  bool hasPreview = true,
}) {
  return AgentWorkspaceFileEntry(
    id: id,
    fileName: fileName,
    kind: kind,
    mimeType: mimeType,
    fileSize: fileSize,
    createdAt: DateTime(2026, 6, 8, 12),
    extractionStatus: status,
    hasPreview: hasPreview,
  );
}

class _FakeWorkspaceActions implements AgentWorkspaceFilesActions {
  _FakeWorkspaceActions(
    List<AgentWorkspaceFileEntry> initialEntries, {
    AgentWorkspaceFileEntry? uploadEntry,
    Map<int, AgentWorkspaceFilePreview> previews = const {},
  }) : _entries = [...initialEntries],
       _uploadEntry = uploadEntry,
       _previews = previews;

  final _controller = StreamController<List<AgentWorkspaceFileEntry>>();
  final List<AgentWorkspaceFileEntry> _entries;
  final AgentWorkspaceFileEntry? _uploadEntry;
  final Map<int, AgentWorkspaceFilePreview> _previews;
  final deletedIds = <int>[];

  Stream<List<AgentWorkspaceFileEntry>> watch() async* {
    yield List<AgentWorkspaceFileEntry>.unmodifiable(_entries);
    yield* _controller.stream;
  }

  void dispose() {
    _controller.close();
  }

  void _emit() {
    if (!_controller.isClosed) {
      _controller.add(List<AgentWorkspaceFileEntry>.unmodifiable(_entries));
    }
  }

  @override
  Future<AgentWorkspaceAddResult> pickAndAddFiles({
    required AgentRun run,
  }) async {
    final upload = _uploadEntry;
    if (upload == null) {
      return const AgentWorkspaceAddResult(addedCount: 0, rejectedCount: 0);
    }
    _entries.add(upload);
    _emit();
    return const AgentWorkspaceAddResult(addedCount: 1, rejectedCount: 0);
  }

  @override
  Future<AgentWorkspaceAddResult> addPickedAttachments({
    required AgentRun run,
    required List<PickedAttachment> attachments,
  }) async {
    return const AgentWorkspaceAddResult(addedCount: 0, rejectedCount: 0);
  }

  @override
  Future<AgentWorkspaceFilePreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentWorkspaceFilesController.previewMaxChars,
  }) async {
    return _previews[fileId];
  }

  @override
  Future<bool> softDelete({required int runId, required int fileId}) async {
    deletedIds.add(fileId);
    _entries.removeWhere((entry) => entry.id == fileId);
    _emit();
    return true;
  }

  @override
  Future<AgentWorkspaceFile?> workspaceFile({
    required int runId,
    required int fileId,
  }) async {
    return null;
  }

  @override
  AgentWorkspaceFileKind classifyAttachment(PickedAttachment attachment) {
    return AgentWorkspaceFileKind.document;
  }
}

Future<void> _pumpFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

Future<void> _pumpUntil(
  WidgetTester tester,
  Finder finder, {
  bool exists = true,
}) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    if (finder.evaluate().isNotEmpty == exists) return;
  }
  fail('${exists ? 'Missing' : 'Still present'}: $finder');
}
