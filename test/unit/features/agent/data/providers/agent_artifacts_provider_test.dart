// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';

import '../../../../../helpers/controlled_deadline_clock.dart';
import '../../../../../helpers/test_database.dart';

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final directory = Directory(p.join(root, name));
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
}

void main() {
  late Directory tempRoot;
  late AppDatabase db;
  late AgentRunRepository runRepository;
  late AgentWorkspaceRepository workspaceRepository;
  late _FakeTransferPort transferPort;
  ProviderContainer? container;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_artifacts_provider_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    runRepository = AgentRunRepository(db);
    workspaceRepository = AgentWorkspaceRepository(db);
    transferPort = _FakeTransferPort();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        agentArtifactTransferPortProvider.overrideWithValue(transferPort),
      ],
    );
  });

  tearDown(() async {
    container?.dispose();
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  for (final calendar in [false, true]) {
    test(
      'stale ${calendar ? 'calendar' : 'email'} editor cannot overwrite a newer draft',
      () async {
        final run = await runRepository.createRun(query: 'q', title: 't');
        const email = AgentEmailDraft(body: 'original');
        const event = AgentCalendarEventDraft(title: 'original');
        final artifact = await workspaceRepository.createArtifact(
          run: run,
          fileName: 'draft.json',
          content: calendar ? event.toJsonString() : email.toJsonString(),
          mimeType: calendar
              ? agentCalendarEventDraftMimeType
              : agentEmailDraftMimeType,
          metadata: calendar ? event.safeMetadata() : email.safeMetadata(),
        );
        final controller = container!.read(agentArtifactsControllerProvider);
        final capturedRevision = calendar
            ? (await controller.calendarEventDraft(
                runId: run.id,
                fileId: artifact.id,
              ))!.revision
            : (await controller.emailDraft(
                runId: run.id,
                fileId: artifact.id,
              ))!.revision;
        final winner = await workspaceRepository.updateArtifactContent(
          runId: run.id,
          fileId: artifact.id,
          content: calendar
              ? const AgentCalendarEventDraft(title: 'newer').toJsonString()
              : const AgentEmailDraft(body: 'newer').toJsonString(),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final saved = calendar
            ? (await controller.saveCalendarEventDraft(
                runId: run.id,
                fileId: artifact.id,
                draft: const AgentCalendarEventDraft(title: 'stale'),
                expectedRevision: capturedRevision,
              )).saved
            : (await controller.saveEmailDraft(
                runId: run.id,
                fileId: artifact.id,
                draft: const AgentEmailDraft(body: 'stale'),
                expectedRevision: capturedRevision,
              )).saved;
        expect(saved, isFalse);
        final current = (await workspaceRepository.getFile(
          runId: run.id,
          fileId: artifact.id,
        ))!;
        expect(current, winner);
        expect(
          await File(current.filePath).readAsString(),
          current.extractedText,
        );
        expect(
          await workspaceRepository.getArtifactRevisions(
            runId: run.id,
            fileId: artifact.id,
          ),
          hasLength(2),
        );
        expect(
          logs.join('\n'),
          contains('event=agent.artifact_draft_save.degraded'),
        );
        expect(logs.join('\n'), isNot(contains('stale')));
      },
    );
  }

  test('mobile export forwards the iPad popover origin to SharePlus', () async {
    const origin = Rect.fromLTWH(640, 280, 48, 48);
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<Object?, Object?>? arguments;
    messenger.setMockMethodCallHandler(channel, (call) async {
      arguments = call.arguments as Map<Object?, Object?>;
      // Match the pinned iPad plugin's admission check.
      if (arguments!['originWidth'] == null ||
          arguments!['originHeight'] == null ||
          (arguments!['originWidth'] as double) <= 0 ||
          (arguments!['originHeight'] as double) <= 0) {
        throw PlatformException(code: 'invalid_share_origin');
      }
      return 'shared';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final clock = _CleanupClock();
    addTearDown(clock.dispose);
    const port = PlatformAgentArtifactTransferPort(useSaveDialog: false);
    final result = await clock.run(
      () => port.saveOrShare(
        bytes: Uint8List.fromList([1]),
        fileName: 'report.pdf',
        mimeType: 'application/pdf',
        dialogTitle: 'Export',
        sharePositionOrigin: origin,
      ),
    );
    expect(result.status, AgentArtifactTransferStatus.completed);
    expect(arguments!['originX'], origin.left);
    expect(arguments!['originY'], origin.top);
    expect(arguments!['originWidth'], origin.width);
    expect(arguments!['originHeight'], origin.height);
    clock.fireNext();
    final path = (arguments!['paths'] as List).single as String;
    await _waitFor(() => !File(path).parent.existsSync());
  });

  test(
    'mobile exports own separate directories and cleanup lifetimes',
    () async {
      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      final paths = <String>[];
      final pendingShare = Completer<String>();
      final secondOpened = Completer<void>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        expect(args['subject'], 'report.pdf');
        paths.add((args['paths'] as List).single as String);
        if (paths.length == 2) secondOpened.complete();
        return paths.length == 1 ? 'shared' : pendingShare.future;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final clock = _CleanupClock();
      addTearDown(clock.dispose);
      final identity = LocalDataIdentity.authenticated('export-owner');
      final port = PlatformAgentArtifactTransferPort(
        identity: identity,
        useSaveDialog: false,
      );
      final first = await clock.run(
        () => port.saveOrShare(
          bytes: Uint8List.fromList([1]),
          fileName: 'report.pdf',
          mimeType: 'application/pdf',
          dialogTitle: 'Export',
        ),
      );
      final second = clock.run(
        () => port.saveOrShare(
          bytes: Uint8List.fromList([2]),
          fileName: 'report.pdf',
          mimeType: 'application/pdf',
          dialogTitle: 'Export',
        ),
      );
      await secondOpened.future;
      final firstPath = paths.first;
      final secondPath = paths.last;
      final firstBytes = await File(firstPath).readAsBytes();
      final cache = await AppDirectories.getCacheDirectory(identity: identity);
      // Cleanup of the first share must not touch a still-open second sheet.
      expect(
        clock.callbacks,
        hasLength(1),
        reason: 'An open share has no cleanup deadline',
      );
      try {
        clock.fireNext();
        // Recursive deletion can unlink the file before its directory.
        await _waitFor(() => !File(firstPath).parent.existsSync());
        expect(await File(secondPath).exists(), isTrue);
        expect(await File(firstPath).parent.exists(), isFalse);
      } finally {
        pendingShare.complete('shared');
      }
      expect((await second).completed, isTrue);
      expect(firstPath, isNot(secondPath));
      clock.fireNext();
      await _waitFor(() => !File(secondPath).parent.existsSync());
      expect(first.completed, isTrue);
      expect(p.basename(firstPath), 'report.pdf');
      expect(p.isWithin(cache.path, firstPath), isTrue);
      expect(p.isWithin(cache.path, secondPath), isTrue);
      expect(firstBytes, [1]);
      expect(await cache.exists(), isTrue);
    },
  );

  test(
    'mobile share failure keeps cleanup ownership and logs failure',
    () async {
      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? sharedPath;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sharedPath =
            ((call.arguments as Map)['paths'] as List).single as String;
        throw PlatformException(code: 'synthetic_share_failure');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final clock = _CleanupClock();
      addTearDown(clock.dispose);
      const port = PlatformAgentArtifactTransferPort(useSaveDialog: false);
      final result = await clock.run(
        () => port.saveOrShare(
          bytes: Uint8List.fromList([1]),
          fileName: 'report.pdf',
          mimeType: 'application/pdf',
          dialogTitle: 'Export',
        ),
      );
      expect(result.status, AgentArtifactTransferStatus.failed);
      expect(
        logs,
        contains(
          allOf(
            contains('agent.artifact_transfer.degraded'),
            contains('errorRuntimeType=ApplicationError'),
            contains('errorCode=attachment_write_failed'),
          ),
        ),
      );
      clock.fireNext();
      await _waitFor(() => !File(sharedPath!).parent.existsSync());
    },
  );

  test('filters generated artifacts from the live workspace stream', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final provider = agentArtifactEntriesProvider(run.id);
    final generated = Completer<List<AgentArtifactEntry>>();
    final subscription = container!.listen(provider, (_, next) {
      final entries = next.asData?.value;
      if (entries != null && entries.isNotEmpty && !generated.isCompleted) {
        generated.complete(entries);
      }
    });
    addTearDown(subscription.close);
    expect(await container!.read(provider.future), isEmpty);
    final source = File(p.join(tempRoot.path, 'notes.txt'));
    await source.writeAsString('workspace notes');
    await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'notes.txt',
      kind: AgentWorkspaceFileKind.document,
    );
    await workspaceRepository.createArtifact(
      run: run,
      fileName: 'report.md',
      content: '# Report',
      mimeType: 'text/markdown',
    );

    void checkReport(AgentArtifactEntry entry) {
      expect(entry.fileName, 'report.md');
      expect(entry.previewKind, AgentArtifactPreviewKind.markdown);
      expect(entry.isGenerated, isTrue);
      expect(entry.canPreview, isTrue);
    }

    final emitted = (await generated.future).single;
    checkReport(emitted);
    await container!.pump();
    final state = container!.read(provider);
    expect(state, isA<AsyncData<List<AgentArtifactEntry>>>());
    final current = state.asData!.value.single;
    expect(current.id, emitted.id);
    checkReport(current);
  });

  test('formats supported previews and redacts unsafe host details', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final markdown = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'notes.md',
      content: 'Alpha ${r'C:\Users\example\secret.txt'}',
      mimeType: 'text/markdown',
    );
    final json = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'data.json',
      content: '{"items":[{"name":"one"}]}',
      mimeType: 'application/json',
    );
    final csv = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'table.csv',
      content: 'name,value\nalpha,1\nbeta,2',
      mimeType: 'text/csv',
    );
    final html = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'page.html',
      content: '<script>alert("x")</script>',
      mimeType: 'text/html',
    );
    final text = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'plain.txt',
      content: 'token=super-secret-token-value',
      mimeType: 'text/plain',
    );

    final controller = container!.read(agentArtifactsControllerProvider);
    final markdownPreview = await controller.preview(
      runId: run.id,
      fileId: markdown.id,
    );
    final jsonPreview = await controller.preview(
      runId: run.id,
      fileId: json.id,
    );
    final csvPreview = await controller.preview(runId: run.id, fileId: csv.id);
    final htmlPreview = await controller.preview(
      runId: run.id,
      fileId: html.id,
    );
    final textPreview = await controller.preview(
      runId: run.id,
      fileId: text.id,
    );

    expect(markdownPreview!.text, contains('[local path]'));
    expect(markdownPreview.text, isNot(contains(r'C:\Users')));
    expect(jsonPreview!.text, contains('"items": ['));
    expect(csvPreview!.text, contains('name'));
    expect(csvPreview.text, contains('alpha'));
    expect(csvPreview.rawText, 'name,value\nalpha,1\nbeta,2');
    expect(csvPreview.sourceText, csvPreview.rawText);
    expect(htmlPreview!.text, contains('<script>'));
    expect(textPreview!.text, contains('[secret redacted]'));
  });

  test('previews UI annotation JSON and Markdown artifacts', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final jsonArtifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'ui_annotation.json',
      content: jsonEncode({
        'ui_annotation_status': 'annotated',
        'coordinate_status': 'partial',
        'elements': [
          {
            'id': 'button_1',
            'label': 'Primary action',
            'bounds': {'x': 0.1, 'y': 0.2, 'width': 0.3, 'height': 0.1},
          },
        ],
        'issues': [
          {'id': 'issue_1', 'summary': 'Tap target is cramped'},
        ],
      }),
      mimeType: 'application/json',
    );
    final markdownArtifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'ui_annotation.md',
      content: '# UI annotation\n\n- Primary action\n- Tap target is cramped',
      mimeType: 'text/markdown',
    );

    final controller = container!.read(agentArtifactsControllerProvider);
    final jsonPreview = await controller.preview(
      runId: run.id,
      fileId: jsonArtifact.id,
    );
    final markdownPreview = await controller.preview(
      runId: run.id,
      fileId: markdownArtifact.id,
    );

    expect(jsonPreview!.previewKind, AgentArtifactPreviewKind.json);
    expect(jsonPreview.text, contains('"ui_annotation_status": "annotated"'));
    expect(jsonPreview.text, contains('"elements": ['));
    expect(markdownPreview!.previewKind, AgentArtifactPreviewKind.markdown);
    expect(markdownPreview.text, contains('# UI annotation'));
    expect(markdownPreview.text, contains('Tap target is cramped'));
  });

  test('truncates previews and reports unsupported artifacts safely', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final longText = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'long.txt',
      content: 'x' * 80,
      mimeType: 'text/plain',
    );
    final unsupported = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'archive.bin',
      content: 'binary-ish text',
      mimeType: 'application/octet-stream',
    );

    final controller = container!.read(agentArtifactsControllerProvider);
    final clipped = await controller.preview(
      runId: run.id,
      fileId: longText.id,
      maxChars: 24,
    );
    final unsupportedPreview = await controller.preview(
      runId: run.id,
      fileId: unsupported.id,
    );

    expect(clipped!.text, hasLength(24));
    expect(clipped.isTruncated, isTrue);
    expect(unsupportedPreview!.text, isNull);
    expect(
      unsupportedPreview.previewKind,
      AgentArtifactPreviewKind.unsupported,
    );
  });

  test(
    'keeps PDFs classified as PDFs when preview text is unavailable',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      final pdf = await workspaceRepository.createBinaryArtifact(
        run: run,
        fileName: 'source.pdf',
        bytes: utf8.encode('%PDF-1.4\n% synthetic'),
        mimeType: 'application/pdf',
      );

      final controller = container!.read(agentArtifactsControllerProvider);
      final preview = await controller.preview(runId: run.id, fileId: pdf.id);

      expect(preview, isNotNull);
      expect(preview!.text, isNull);
      expect(preview.previewKind, AgentArtifactPreviewKind.pdf);
      expect(preview.entry.previewKind, AgentArtifactPreviewKind.pdf);
      expect(preview.entry.canPreview, isFalse);
    },
  );

  test('exports app-owned artifact bytes with sanitized filename', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'report name',
      content: 'export me',
      mimeType: 'text/plain',
    );

    final result = await container!
        .read(agentArtifactsControllerProvider)
        .exportArtifact(
          runId: run.id,
          fileId: artifact.id,
          dialogTitle: 'Save artifact',
          sharePositionOrigin: const Rect.fromLTWH(20, 30, 48, 48),
        );

    expect(result.completed, isTrue);
    expect(transferPort.fileName, 'report_name.txt');
    expect(
      transferPort.sharePositionOrigin,
      const Rect.fromLTWH(20, 30, 48, 48),
    );
    expect(String.fromCharCodes(transferPort.bytes!), 'export me');
    expect(transferPort.fileName, isNot(contains(r'C:\Users')));
    expect(
      safeArtifactExportFileName(
        r'C:\Users\example\unsafe report',
        mimeType: 'application/json',
      ),
      'unsafe_report.json',
    );
  });

  test('the picker keeps running past the unattended storage budget', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'report.txt',
      content: 'export me',
      mimeType: 'text/plain',
    );
    final clock = ControlledDeadlineClock();
    final port = _SlowTransferPort(const Duration(milliseconds: 600));
    final controller = AgentArtifactsController(
      repository: _ScriptedWorkspaceRepository(
        db,
        readBytes: () async => utf8.encode('export me'),
      ),
      transferPort: port,
      storageBudget: const Duration(milliseconds: 200),
    );

    final export = clock.run(
      () => controller.exportArtifact(
        runId: run.id,
        fileId: artifact.id,
        dialogTitle: 'Save artifact',
      ),
    );

    await port.opened.future;
    clock.elapse(port.delay);
    final result = await export;

    // The picker waits for a human; only the storage read is time-boxed.
    expect(port.invoked, isTrue);
    expect(result.status, AgentArtifactTransferStatus.completed);
  });

  test('a storage-read timeout is unknown, not a failure', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'report.txt',
      content: 'export me',
      mimeType: 'text/plain',
    );
    final port = _SlowTransferPort(Duration.zero);
    final stalledRead = Completer<List<int>?>();
    addTearDown(() {
      if (!stalledRead.isCompleted) stalledRead.complete(null);
    });
    final controller = AgentArtifactsController(
      repository: _ScriptedWorkspaceRepository(
        db,
        readBytes: () => stalledRead.future,
      ),
      transferPort: port,
      storageBudget: const Duration(milliseconds: 20),
    );

    final result = await controller.exportArtifact(
      runId: run.id,
      fileId: artifact.id,
      dialogTitle: 'Save artifact',
    );

    expect(result.status, AgentArtifactTransferStatus.outcomeUnknown);
    expect(result.status, isNot(AgentArtifactTransferStatus.failed));
    expect(result.completed, isFalse);
    expect(port.invoked, isFalse);
  });

  test(
    'loaded oversized artifacts keep content and fail save validation',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      final controller = container!.read(agentArtifactsControllerProvider);
      final email = await workspaceRepository.createArtifact(
        run: run,
        fileName: 'oversized_email.json',
        mimeType: agentEmailDraftMimeType,
        content: jsonEncode({
          'version': 1,
          'to': ['a@example.com'],
          'subject': 'Subject',
          'body': 'x' * 500001,
          'status': 'ready',
        }),
        metadata: {'artifactType': agentEmailDraftArtifactType},
      );
      final loadedEmail = await controller.emailDraft(
        runId: run.id,
        fileId: email.id,
      );
      expect(loadedEmail, isNotNull);
      expect(loadedEmail!.draft.body, hasLength(500001));
      final emailSave = await controller.saveEmailDraft(
        runId: run.id,
        fileId: email.id,
        draft: loadedEmail.draft,
        expectedRevision: loadedEmail.revision,
      );
      expect(emailSave.saved, isFalse);
      expect(
        loadedEmail.draft.validate().has(
          AgentEmailDraftValidationIssue.invalidBody,
        ),
        isTrue,
      );
      final calendar = await workspaceRepository.createArtifact(
        run: run,
        fileName: 'oversized_calendar.json',
        mimeType: agentCalendarEventDraftMimeType,
        content: jsonEncode({
          'version': 1,
          'title': 'Meeting',
          'startTime': '2026-06-30T09:00:00Z',
          'endTime': '2026-06-30T10:00:00Z',
          'attendees': List.generate(101, (i) => 'guest$i@example.com'),
          'status': 'ready',
        }),
        metadata: {'artifactType': agentCalendarEventDraftArtifactType},
      );
      final loadedCalendar = await controller.calendarEventDraft(
        runId: run.id,
        fileId: calendar.id,
      );
      expect(loadedCalendar, isNotNull);
      expect(loadedCalendar!.draft.attendees, hasLength(101));
      expect(
        loadedCalendar.draft.validate().has(
          AgentCalendarEventDraftValidationIssue.tooManyAttendees,
        ),
        isTrue,
      );
      final calendarSave = await controller.saveCalendarEventDraft(
        runId: run.id,
        fileId: calendar.id,
        draft: loadedCalendar.draft,
        expectedRevision: loadedCalendar.revision,
      );
      expect(calendarSave.saved, isFalse);
    },
  );

  test('parses and saves email draft artifacts with safe metadata', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    const initialDraft = AgentEmailDraft(
      to: ['private.recipient@example.com'],
      subject: 'Private Subject',
      body: 'Private body',
      status: AgentEmailDraftStatus.ready,
    );
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'email_draft.json',
      content: initialDraft.toJsonString(),
      mimeType: agentEmailDraftMimeType,
      metadata: {
        ...initialDraft.safeMetadata(),
        'subject': initialDraft.subject,
        'to': initialDraft.to.single,
        'body': initialDraft.body,
      },
    );

    final controller = container!.read(agentArtifactsControllerProvider);
    final parsed = await controller.emailDraft(
      runId: run.id,
      fileId: artifact.id,
    );

    expect(parsed, isNotNull);
    expect(parsed!.draft.to, initialDraft.to);
    expect(parsed.draft.subject, initialDraft.subject);
    expect(parsed.draft.body, initialDraft.body);
    expect(
      AgentArtifactsController.previewKindFor(
        artifact,
        metadata: workspaceRepository.decodeMetadata(artifact.metadata),
      ),
      AgentArtifactPreviewKind.emailDraft,
    );

    const updatedDraft = AgentEmailDraft(
      to: ['updated.recipient@example.com'],
      subject: 'Updated Subject',
      body: 'Updated private body',
      status: AgentEmailDraftStatus.ready,
    );
    final result = await controller.saveEmailDraft(
      runId: run.id,
      fileId: artifact.id,
      draft: updatedDraft,
      expectedRevision: parsed.revision,
    );

    expect(result.saved, isTrue);
    final updated = await workspaceRepository.getFile(
      runId: run.id,
      fileId: artifact.id,
    );
    expect(updated, isNotNull);
    expect(updated!.extractedText, contains('Updated private body'));
    final metadata = workspaceRepository.decodeMetadata(updated.metadata);
    expect(metadata['artifactType'], agentEmailDraftArtifactType);
    expect(metadata['recipientCount'], 1);
    expect(metadata['draftStatus'], AgentEmailDraftStatus.ready.jsonName);
    final encodedMetadata = jsonEncode(metadata);
    for (final sensitive in const [
      'updated.recipient@example.com',
      'Updated Subject',
      'Updated private body',
      'private.recipient@example.com',
      'Private Subject',
      'Private body',
    ]) {
      expect(encodedMetadata, isNot(contains(sensitive)));
    }
  });

  test(
    'parses and saves calendar event draft artifacts with safe metadata',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      const initialDraft = AgentCalendarEventDraft(
        title: 'Private Event',
        startTime: '2026-06-30T09:00:00+02:00',
        endTime: '2026-06-30T10:00:00+02:00',
        timeZone: 'Europe/Warsaw',
        attendees: ['private.attendee@example.com'],
        description: 'Private agenda',
        status: AgentCalendarEventDraftStatus.ready,
      );
      final artifact = await workspaceRepository.createArtifact(
        run: run,
        fileName: 'calendar_event_draft.json',
        content: initialDraft.toJsonString(),
        mimeType: agentCalendarEventDraftMimeType,
        metadata: {
          ...initialDraft.safeMetadata(),
          'title': initialDraft.title,
          'attendees': initialDraft.attendees.single,
          'description': initialDraft.description,
        },
      );

      final controller = container!.read(agentArtifactsControllerProvider);
      final parsed = await controller.calendarEventDraft(
        runId: run.id,
        fileId: artifact.id,
      );

      expect(parsed, isNotNull);
      expect(parsed!.draft.title, initialDraft.title);
      expect(parsed.draft.attendees, initialDraft.attendees);
      expect(parsed.draft.description, initialDraft.description);
      expect(
        AgentArtifactsController.previewKindFor(
          artifact,
          metadata: workspaceRepository.decodeMetadata(artifact.metadata),
        ),
        AgentArtifactPreviewKind.calendarEventDraft,
      );

      const updatedDraft = AgentCalendarEventDraft(
        title: 'Updated Event',
        startTime: '2026-06-30T11:00:00+02:00',
        endTime: '2026-06-30T11:30:00+02:00',
        timeZone: 'Europe/Warsaw',
        attendees: ['updated.attendee@example.com'],
        description: 'Updated private agenda',
        status: AgentCalendarEventDraftStatus.ready,
      );
      final result = await controller.saveCalendarEventDraft(
        runId: run.id,
        fileId: artifact.id,
        draft: updatedDraft,
        expectedRevision: parsed.revision,
      );

      expect(result.saved, isTrue);
      final updated = await workspaceRepository.getFile(
        runId: run.id,
        fileId: artifact.id,
      );
      expect(updated, isNotNull);
      expect(updated!.extractedText, contains('Updated private agenda'));
      final metadata = workspaceRepository.decodeMetadata(updated.metadata);
      expect(metadata['artifactType'], agentCalendarEventDraftArtifactType);
      expect(metadata['attendeeCount'], 1);
      expect(
        metadata['draftStatus'],
        AgentCalendarEventDraftStatus.ready.jsonName,
      );
      final encodedMetadata = jsonEncode(metadata);
      for (final sensitive in const [
        'private.attendee@example.com',
        'Private Event',
        'Private agenda',
        'updated.attendee@example.com',
        'Updated Event',
        'Updated private agenda',
      ]) {
        expect(encodedMetadata, isNot(contains(sensitive)));
      }
    },
  );
}

class _CleanupClock {
  final callbacks = <void Function()>[];
  final _timers = <Timer>[];

  Future<T> run<T>(Future<T> Function() action) => runZoned(
    action,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        if (duration == const Duration(minutes: 5)) {
          _timers.add(timer);
          callbacks.add(() {
            timer.cancel();
            callback();
          });
        }
        return timer;
      },
    ),
  );

  void fireNext() => callbacks.removeAt(0)();
  void dispose() {
    for (final timer in _timers) {
      timer.cancel();
    }
  }
}

/// Stands in for the workspace repository so the storage read can be made
/// slow or immediate without touching the clock.
class _ScriptedWorkspaceRepository extends AgentWorkspaceRepository {
  _ScriptedWorkspaceRepository(super.db, {required this.readBytes});

  final Future<List<int>?> Function() readBytes;

  @override
  Future<List<int>?> readStoredFileBytes({
    required int runId,
    required int fileId,
  }) => readBytes();
}

/// A picker that keeps the user waiting. The export must not give up on it.
class _SlowTransferPort implements AgentArtifactTransferPort {
  _SlowTransferPort(this.delay);

  final Duration delay;
  final opened = Completer<void>();
  bool invoked = false;

  @override
  Future<AgentArtifactTransferResult> saveOrShare({
    required Uint8List bytes,
    required String fileName,
    required String? mimeType,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    invoked = true;
    opened.complete();
    await Future<void>.delayed(delay);
    return const AgentArtifactTransferResult(
      status: AgentArtifactTransferStatus.completed,
    );
  }
}

class _FakeTransferPort implements AgentArtifactTransferPort {
  String? fileName;
  Uint8List? bytes;
  Rect? sharePositionOrigin;

  @override
  Future<AgentArtifactTransferResult> saveOrShare({
    required Uint8List bytes,
    required String fileName,
    required String? mimeType,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    this.bytes = bytes;
    this.sharePositionOrigin = sharePositionOrigin;
    this.fileName = fileName;
    return const AgentArtifactTransferResult(
      status: AgentArtifactTransferStatus.completed,
    );
  }
}

/// Waits for real file work. A full machine may take long over it, so only the
/// time limit of the test itself ends a wait for something that never comes.
Future<void> _waitFor(bool Function() condition) async {
  while (!condition()) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}
