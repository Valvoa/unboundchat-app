// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_download.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

class _HeldSql extends QueryInterceptor {
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.startsWith('INSERT INTO "agent_workspace_files"')) {
      // Durable workspace publication now owns a transaction. Inspect through
      // its executor: an outside repository read queues behind this held
      // transaction and would prevent the test from ever sending Stop.
      expect(
        await executor.runSelect('SELECT * FROM agent_workspace_files', []),
        isEmpty,
      );
      entered.complete();
      await release.future;
    }
    return executor.runInsert(statement, args);
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  Future<String> dir(String name) async =>
      (await Directory('$root/$name').create()).path;
  @override
  Future<String?> getApplicationDocumentsPath() => dir('documents');
  @override
  Future<String?> getApplicationSupportPath() => dir('support');
  @override
  Future<String?> getTemporaryPath() => dir('temporary');
  @override
  Future<String?> getApplicationCachePath() => dir('cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'Stop waits real copied file and held workspace SQL publication before source deletion',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'browser_download_publication_',
      );
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.path);
      AppDirectories.clearCache();
      final sql = _HeldSql();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(sql),
      );
      final run = await AgentRunRepository(
        db,
      ).createRun(query: 'controlled source', title: 'controlled');
      final repository = AgentWorkspaceRepository(db);
      final source = await File(
        '${root.path}/download.txt',
      ).writeAsString('Actual complete downloaded bytes.');
      final engine = _Downloads([
        BrowserDownloadCandidate(
          path: source.path,
          name: 'download.txt',
          bytes: source.lengthSync(),
        ),
        BrowserDownloadCandidate(
          path: source.path,
          name: 'next.txt',
          bytes: source.lengthSync(),
        ),
      ])..deleteSources = true;
      var saverCalls = 0;
      final service = AgentBrowserSessionService(
        engine: engine,
        saveDownload: (runId, path, name, bytes, mime) async {
          saverCalls++;
          final file = await repository.addFileFromPath(
            run: run,
            sourcePath: path,
            fileName: name,
            kind: AgentWorkspaceFileKind.data,
            mimeType: mime,
            extractText: false,
          );
          return AgentBrowserDownloadedFile(
            fileId: file.id,
            name: file.fileName,
            bytes: file.fileSize,
          );
        },
      );
      final stop = Completer<void>();
      try {
        await service.openUrl(runId: run.id, url: 'https://example.com');
        var settled = false;
        final collection = service
            .collectDownloadedFiles(run.id, cancellationSignal: stop.future)
            .whenComplete(() => settled = true);
        final cancelled = expectLater(
          collection,
          throwsA(isA<BrowserSessionException>()),
        );
        await sql.entered.future;
        stop.complete();
        await Future<void>.delayed(Duration.zero);
        expect(settled, isFalse);
        expect(
          engine.closeCalls,
          0,
          reason:
              'The original browser source remains owned while SQL is pending',
        );
        expect(await source.exists(), isTrue);
        expect(engine.acknowledged, isEmpty);
        sql.release.complete();
        await cancelled;
        final files = await repository.getFiles(run.id);
        expect(files, hasLength(1));
        expect(
          await File(files.single.filePath).readAsString(),
          'Actual complete downloaded bytes.',
        );
        expect(saverCalls, 1);
        expect(engine.acknowledged, isEmpty);
        expect(engine.closeCalls, 1);
        expect(await source.exists(), isFalse);
      } finally {
        if (!sql.release.isCompleted) sql.release.complete();
        await service.dispose();
        await db.close();
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPaths;
        await root.delete(recursive: true);
      }
    },
  );

  for (final stage in ['take', 'ack']) {
    test(
      'held native $stage is cancelled and retired without starting further publication',
      () async {
        final engine =
            _Downloads([
                const BrowserDownloadCandidate(
                  path: 'owned-source',
                  name: 'file.txt',
                  bytes: 1,
                ),
              ])
              ..holdTake = stage == 'take'
              ..holdAck = stage == 'ack';
        var saves = 0;
        final service = AgentBrowserSessionService(
          engine: engine,
          saveDownload: (a, b, c, d, e) async {
            saves++;
            return const AgentBrowserDownloadedFile(
              fileId: 1,
              name: 'file.txt',
              bytes: 1,
            );
          },
        );
        await service.openUrl(runId: 1, url: 'https://example.com');
        final stop = Completer<void>();
        final result = service.collectDownloadedFiles(
          1,
          cancellationSignal: stop.future,
        );
        final cancelled = expectLater(
          result,
          throwsA(isA<BrowserSessionException>()),
        );
        await (stage == 'take'
            ? engine.takeEntered.future
            : engine.ackEntered.future);
        stop.complete();
        await cancelled;
        expect(engine.closeCalls, 1);
        expect(saves, stage == 'take' ? 0 : 1);
        await service.dispose();
      },
    );
  }

  test(
    'timeout waits started publication before owned source retirement',
    () async {
      final engine = _Downloads([
        const BrowserDownloadCandidate(
          path: 'owned-source',
          name: 'file.txt',
          bytes: 1,
        ),
      ]);
      final entered = Completer<void>();
      final publication = Completer<AgentBrowserDownloadedFile>();
      final service = AgentBrowserSessionService(
        engine: engine,
        defaultTimeout: const Duration(milliseconds: 10),
        saveDownload: (a, b, c, d, e) {
          entered.complete();
          return publication.future;
        },
      );
      await service.openUrl(runId: 1, url: 'https://example.com');
      var returned = false;
      final outcome = service
          .collectDownloadedFiles(1)
          .whenComplete(() => returned = true);
      final failed = expectLater(
        outcome,
        throwsA(
          isA<BrowserSessionException>().having(
            (e) => e.status,
            'status',
            BrowserNavigationStatus.timedOut,
          ),
        ),
      );
      await entered.future;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(returned, isFalse);
      expect(engine.closeCalls, 0);
      publication.complete(
        const AgentBrowserDownloadedFile(fileId: 1, name: 'file.txt', bytes: 1),
      );
      await failed;
      expect(engine.closeCalls, 1);
      expect(engine.acknowledged, isEmpty);
      await service.dispose();
    },
  );

  test(
    'cancellation exposes failed started saver but still retires native source owner',
    () async {
      final engine = _Downloads([
        const BrowserDownloadCandidate(
          path: 'owned-source',
          name: 'file.txt',
          bytes: 1,
        ),
      ]);
      final entered = Completer<void>();
      final publication = Completer<AgentBrowserDownloadedFile>();
      final service = AgentBrowserSessionService(
        engine: engine,
        saveDownload: (a, b, c, d, e) {
          entered.complete();
          return publication.future;
        },
      );
      await service.openUrl(runId: 1, url: 'https://example.com');
      final stop = Completer<void>();
      final outcome = service.collectDownloadedFiles(
        1,
        cancellationSignal: stop.future,
      );
      final failed = expectLater(outcome, throwsA(isA<StateError>()));
      await entered.future;
      stop.complete();
      await Future<void>.delayed(Duration.zero);
      expect(engine.closeCalls, 0);
      publication.completeError(StateError('controlled publication failure'));
      await failed;
      expect(engine.closeCalls, 1);
      expect(service.sessionsForRun(1), isEmpty);
      expect(engine.acknowledged, isEmpty);
    },
  );
}

class _Downloads extends Fake
    implements BrowserSessionEngine, BrowserDownloadSessionEngine {
  _Downloads(this.candidates);
  final List<BrowserDownloadCandidate> candidates;
  final takeEntered = Completer<void>();
  final ackEntered = Completer<void>();
  final takeGate = Completer<List<BrowserDownloadCandidate>>();
  final ackGate = Completer<void>();
  final acknowledged = <String>[];
  bool deleteSources = false;
  bool holdTake = false;
  bool holdAck = false;
  int closeCalls = 0;
  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async => BrowserNavigationResult.completed(
    session: BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
      now: DateTime.utc(2026),
    ),
  );
  @override
  Future<List<BrowserDownloadCandidate>> takeDownloads(String sessionId) {
    takeEntered.complete();
    return holdTake ? takeGate.future : Future.value(candidates);
  }

  @override
  Future<void> acknowledgeDownload(String sessionId, String path) {
    acknowledged.add(path);
    ackEntered.complete();
    return holdAck ? ackGate.future : Future.value();
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closeCalls++;
    if (holdTake && !takeGate.isCompleted) {
      takeGate.completeError(const BrowserSessionException.cancelled());
    }
    if (holdAck && !ackGate.isCompleted) {
      ackGate.completeError(const BrowserSessionException.cancelled());
    }
    for (final candidate
        in deleteSources ? candidates : <BrowserDownloadCandidate>[]) {
      final source = File(candidate.path);
      if (await source.exists()) await source.delete();
    }
  }
}
