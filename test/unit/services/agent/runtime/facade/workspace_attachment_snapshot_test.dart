// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../features/workspace/data/workspace_document_snapshot_test.dart';
import '../identity/runtime_context_snapshot_test.dart'
    show CountingWorkspaceReader;
import '../learning/learning_rig.dart' show LearningRig, ParentTurn;

class _Models extends Fake implements AgentModelResolver {
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      const ModelCapabilityProfile(
        supportsTools: false,
        supportsServerWebSearch: false,
        supportsVision: true,
        replayKind: ProviderReplayKind.none,
        contextLength: 200000,
        cacheRoute: PromptCacheRoute.none,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DocumentSnapshotFixture fixture;
  late LearningRig rig;
  late ParentTurn parent;
  late CountingWorkspaceReader reader;
  late WorkspaceFileStore files;
  const model = UnifiedModel(
    id: 'synthetic-vision',
    name: 'Synthetic',
    provider: ApiProviderType.openAi,
    supportsVision: true,
  );
  setUp(() async {
    fixture = DocumentSnapshotFixture();
    await fixture.open();
    rig = await LearningRig.create();
    // This fixture provider is ScriptedModel only: no credentials or network.
    parent = await rig.liveTurn('create isolated serialization scope');
    reader = CountingWorkspaceReader();
    files = DriftWorkspaceFileStore(
      fixture.db,
      fixture.storage,
      reader: reader,
      legacyProjects: fixture.files.legacyProjects,
    );
  });
  tearDown(() => fixture.close());

  Future<List<ChatMessage>> serializeRows(List<SessionMessage> rows) {
    final request = TurnRequest(
      scope: parent.scope,
      prompt: parent.prompt,
      newInput: const [],
      policy: TurnPolicy.live,
      steering: SteeringQueueImpl(),
    );
    final context = FacadeTurnLoopContext(
      store: rig.sessions,
      files: files,
      compressor: ContextCompressor(texts: const HermesPromptTextsAdapter()),
      models: _Models(),
      gateway: rig.gateway,
    );
    return context.serialize(request, rows, model);
  }

  SessionMessage userRow(int seq, SessionContentPart part) => SessionMessage(
    id: seq,
    sessionId: parent.scope.session.id,
    seq: seq,
    role: SessionRole.user,
    kind: SessionMessageKind.normal,
    content: [part],
    active: true,
    createdAt: DateTime.utc(2026),
  );

  /// Session sink lines plus the full structured lines from debugPrint.
  List<String> captureLogs() {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final previousDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
    addTearDown(() => debugPrint = previousDebugPrint);
    return logs;
  }

  Future<List<ChatMessage>> serialize(SessionContentPart part) =>
      serializeRows([userRow(1, part)]);

  Future<WorkspaceEntry> source(String path, String text) async {
    await fixture.write(path, utf8.encode(text));
    return (await fixture.files.stat(
      DocumentSnapshotFixture.scope,
      WorkspacePath.parse(path),
    ))!;
  }

  SessionAttachmentPart attachment(
    WorkspaceEntry entry, {
    String? uuid,
    int? revision,
    bool noRevision = false,
  }) => SessionAttachmentPart(
    file: WorkspaceFileRef(
      fileUuid: uuid ?? entry.fileUuid,
      path: entry.path,
      revision: noRevision ? null : revision ?? entry.revision,
    ),
    fileName: entry.path.name,
    mimeType: entry.mimeType ?? 'text/plain',
    sizeBytes: entry.sizeBytes,
  );

  for (final count in [2105, 30005]) {
    test(
      'actual attachment count=$count retains30000 prefix through pure bounded pages',
      () async {
        final body = List.filled(count, 'x').join('\n');
        final entry = await source('/home/source.txt', body);
        final result = await serialize(attachment(entry));
        expect(
          result.last.content,
          '[Attached file: source.txt]\n'
          '${List.filled(count < 30000 ? count : 30000, 'x').join('\n')}'
          '${count < 30000 ? '' : '\n[Attached file truncated: sent the first 59999 of 60009 characters of the extracted text; the rest was not sent.]'}',
        );
        expect(reader.calls, 1);
      },
    );
  }

  test(
    'wire serialization keeps original60000 character limit after snapshot prefix',
    () async {
      final entry = await source('/home/source.txt', 'x' * 100000);
      final result = await serialize(attachment(entry));
      expect(
        result.last.content,
        '[Attached file: source.txt]\n${'x' * 60000}\n'
        '[Attached file truncated: sent the first 60000 of 100000 characters of the extracted text; the rest was not sent.]',
      );
      expect(reader.calls, 1);
    },
  );

  test('truncation log names no file, path or text', () async {
    final logs = captureLogs();
    final entry = await source(
      '/home/zqsentinelname.txt',
      'zqsentineltext ' * 7000,
    );
    final result = await serialize(attachment(entry));
    expect(result.last.content, contains('[Attached file truncated:'));
    final log = logs.join('\n');
    expect(log, contains('repair=attachment_truncated'));
    expect(log, isNot(contains('zqsentinelname')));
    expect(log, isNot(contains(entry.path.display)));
    expect(log, isNot(contains('zqsentineltext')));
  });

  test('scanned PDF says it has no readable text, with its note', () async {
    final logs = captureLogs();
    files = fixture.files;
    fixture.pdf.category = FixedPdfCategory.empty;
    fixture.pdf.text = '';
    await fixture.write('/home/scan.pdf', utf8.encode('%PDF-scan'));
    final entry = (await fixture.files.stat(
      DocumentSnapshotFixture.scope,
      WorkspacePath.parse('/home/scan.pdf'),
    ))!;
    expect(
      (await serialize(attachment(entry))).last.content,
      '[Attached file has no readable text: scan.pdf — PDF has no text layer.]',
    );
    final log = logs.join('\n');
    expect(log, contains('repair=attachment_no_text'));
    expect(log, isNot(contains('scan.pdf')));
    expect(log, isNot(contains('PDF has no text layer.')));
  });

  test(
    'legacy preview never carries the extraction note of the bytes',
    () async {
      files = fixture.files;
      fixture.pdf.category = FixedPdfCategory.empty;
      fixture.pdf.text = '';
      await fixture.write('/home/scan.pdf', utf8.encode('%PDF-scan'));
      await fixture.preview('/home/scan.pdf', 'stored legacy preview');
      final entry = (await fixture.files.stat(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/scan.pdf'),
      ))!;
      final content = (await serialize(attachment(entry))).last.content;
      expect(content, '[Attached file: scan.pdf]\nstored legacy preview');
      expect(content, isNot(contains('PDF has no text layer.')));
    },
  );

  test(
    'attachment head rewrite during parse cannot blend immutable selected pages',
    () async {
      final body = List.filled(2105, 'old').join('\n');
      final entry = await source('/home/source.txt', body);
      reader.afterParse = () async {
        reader.afterParse = null;
        await fixture.write('/home/source.txt', utf8.encode('new head'));
      };
      final result = await serialize(attachment(entry));
      expect(result.last.content, '[Attached file: source.txt]\n$body');
      expect(reader.calls, 1);
    },
  );

  for (final kind in [
    'absent',
    'staleRevision',
    'foreignUuid',
    'missingRevision',
    'invalidRevision',
  ]) {
    test(
      'attachment exact current ref $kind is unavailable before extraction',
      () async {
        final entry = await source('/home/source.txt', 'private permission');
        if (kind == 'absent') {
          await fixture.files.delete(
            DocumentSnapshotFixture.scope,
            entry.path,
            actor: WorkspaceActor.user,
          );
        }
        if (kind == 'staleRevision') {
          await fixture.write('/home/source.txt', utf8.encode('new revision'));
        }
        final part = attachment(
          entry,
          uuid: kind == 'foreignUuid'
              ? 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
              : null,
          noRevision: kind == 'missingRevision',
          revision: kind == 'invalidRevision' ? 0 : null,
        );
        final result = await serialize(part);
        expect(
          result.last.content,
          '[Attached file unavailable: /home/source.txt]',
        );
        expect(reader.calls, 0);
      },
    );
  }

  test(
    'new file lifetime at same path cannot reuse original attachment permission',
    () async {
      final entry = await source('/home/source.txt', 'old lifetime');
      await fixture.db.customStatement(
        "UPDATE workspace_files SET file_uuid='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb' WHERE path='source.txt'",
      );
      expect(
        (await serialize(attachment(entry))).last.content,
        '[Attached file unavailable: /home/source.txt]',
      );
      expect(reader.calls, 0);
    },
  );

  Future<WorkspaceEntry> unreadable() async {
    // A zero byte (as in a UTF-16 text file) makes text extraction refuse it.
    await fixture.write('/home/unicode.txt', [
      ...utf8.encode('a'),
      0,
      ...utf8.encode('b'),
    ]);
    return (await fixture.files.stat(
      DocumentSnapshotFixture.scope,
      WorkspacePath.parse('/home/unicode.txt'),
    ))!;
  }

  test(
    'unreadable attachment becomes a could-not-be-read line and logs degradation',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final entry = await unreadable();
      final result = await serialize(attachment(entry));
      expect(
        result.last.content,
        '[Attached file could not be read: ${entry.path.display}]',
      );
      expect(
        logs.join(),
        contains('event=agent.runtime_serialization.degraded'),
      );
      expect(logs.join(), isNot(contains('unicode.txt')));
    },
  );

  test(
    'unreadable attachment in history does not block a later text message',
    () async {
      final entry = await unreadable();
      final result = await serializeRows([
        userRow(1, attachment(entry)),
        userRow(2, const SessionTextPart('hello')),
      ]);
      // The failed turn left no reply, so both user rows merge into one turn.
      expect(
        result.last.content,
        '[Attached file could not be read: ${entry.path.display}]\n\nhello',
      );
    },
  );

  test(
    'actual image bytes bind exact current UUID and revision with original declared MIME',
    () async {
      final entry = await source('/home/source.png', 'synthetic image source');
      final result = await serialize(
        SessionImagePart(
          file: WorkspaceFileRef(
            fileUuid: entry.fileUuid,
            path: entry.path,
            revision: entry.revision,
          ),
          mimeType: 'image/png',
        ),
      );
      expect(
        result.last.images.single.base64Data,
        base64Encode(utf8.encode('synthetic image source')),
      );
      expect(result.last.images.single.mimeType, 'image/png');
      expect(reader.calls, 0);
    },
  );

  test(
    'image without original current revision does not gain new byte authority',
    () async {
      final entry = await source('/home/source.png', 'synthetic image source');
      final result = await serialize(
        SessionImagePart(
          file: WorkspaceFileRef(fileUuid: entry.fileUuid, path: entry.path),
          mimeType: 'image/png',
        ),
      );
      expect(result.last.content, '[image unavailable: /home/source.png]');
      expect(result.last.images, isEmpty);
    },
  );

  test(
    'token cancellation waits for held extraction and refuses late serialized content',
    () async {
      final entry = await source('/home/source.txt', 'held exact source');
      final entered = Completer<void>();
      final release = Completer<void>();
      reader.afterParse = () async {
        entered.complete();
        await release.future;
      };
      var settled = false;
      final pending = expectLater(
        serialize(attachment(entry)),
        throwsA(isA<AgentRunCancelledException>()),
      ).then<void>((_) => settled = true);
      await entered.future;
      parent.scope.token.cancel();
      await Future<void>.value();
      expect(settled, false);
      expect(reader.calls, 1);
      release.complete();
      await pending;
      expect(settled, true);
    },
  );

  test(
    'private attachment ignores forged preview and authenticates original selected bytes',
    () async {
      final private = await fixture.privatePdf(utf8.encode('%PDF-private'));
      files = private.adapter;
      fixture.pdf.text = 'actual authenticated text';
      await fixture.preview('/home/private.pdf', 'forged plaintext');
      final entry = (await fixture.files.stat(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/private.pdf'),
      ))!;
      expect(
        (await serialize(attachment(entry))).last.content,
        '[Attached file: private.pdf]\nactual authenticated text',
      );
      expect(fixture.pdf.calls, 1);
    },
  );

  test(
    'corrupt private attachment refuses rather than disguising corruption as unavailable',
    () async {
      final private = await fixture.privatePdf(utf8.encode('%PDF-private'));
      files = private.adapter;
      final data = await private.ciphertext.readAsBytes();
      data[data.length - 1] ^= 1;
      await private.ciphertext.writeAsBytes(data, flush: true);
      final entry = (await fixture.files.stat(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/private.pdf'),
      ))!;
      await expectLater(
        serialize(attachment(entry)),
        throwsA(isA<PrivateFileException>()),
      );
      expect(fixture.pdf.calls, 0);
    },
  );
}
