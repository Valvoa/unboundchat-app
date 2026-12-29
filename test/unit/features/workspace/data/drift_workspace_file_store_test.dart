// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/workspace/data/workspace_history.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/database/migrations/migration_v58.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_generation_reconciliation.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_native_io.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/run_workspace_bridge.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_text_slice_cache.dart';
import 'package:unboundchat/services/agent/runtime/identity/runtime_context_file_reader.dart';

import '../../../../helpers/test_database.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

final class _HeldWorkspaceStorage extends WorkspaceStoragePaths {
  _HeldWorkspaceStorage(
    super.root, {
    required super.identity,
    required super.admission,
  });
  final published = Completer<void>();
  final commit = Completer<void>();
  @override
  Future<String> writeUnique(String uuid, Uint8List bytes) async {
    // The virtual entry point retains the actual journaled native publication.
    final locator = await super.writeUnique(uuid, bytes);
    published.complete();
    await commit.future;
    return locator;
  }
}

class _SnapshotBootstrap extends SecureStorageService {
  String? journal;
  @override
  Future<String?> readPrivateFileBootstrap() async => journal;
  @override
  Future<void> writePrivateFileBootstrap(String value) async => journal = value;
  @override
  Future<void> deletePrivateFileBootstrap() async => journal = null;
}

class _SnapshotTextReader extends WorkspaceTextReader {
  int parses = 0;
  Future<void> Function()? onParse;
  @override
  Future<WorkspaceTextSnapshot> loadBytes(
    WorkspaceEntry entry,
    Uint8List bytes, {
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    parses++;
    await onParse?.call();
    return super.loadBytes(
      entry,
      bytes,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
  }
}

class _SnapshotCloseCalls extends PrivateFileNativeCalls {
  _SnapshotCloseCalls(super.handle, this.entered, this.release);
  final Completer<void> entered;
  final Completer<void> release;
  @override
  Future<void> close() async {
    await super.close();
    if (!entered.isCompleted) {
      entered.complete();
    }
    await release.future;
  }
}

class _DeniedHistoryCleanup extends WorkspaceStoragePaths {
  _DeniedHistoryCleanup(super.root);
  @override
  Future<void> discardUnreferenced(String locator) =>
      Future.error(const FileSystemException('injected unlink refusal'));
}

void main() {
  late AppDatabase db;
  late DriftWorkspaceFileStore store;
  late Directory root;
  const scope = WorkspaceScopeBinding(conversationId: 1, projectId: 1);
  const actor = WorkspaceActor.agent;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    await db.customStatement("INSERT INTO projects (name) VALUES ('project')");
    root = Directory('build/workspace-store-test');
    if (await root.exists()) await root.delete(recursive: true);
    await root.create(recursive: true);
    addTearDown(() => root.delete(recursive: true));
    final paths = WorkspaceStoragePaths(root);
    store = DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
  });

  const privateUuid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const privateKey =
      '1111111111111111111111111111111111111111111111111111111111111111';
  Future<
    ({
      ManifestPrivateFileStore engine,
      _SnapshotBootstrap bootstrap,
      PrivateFileOperationOwner owner,
      LocalDataWorkAdmissionBarrier admission,
    })
  >
  privateEngine({
    AppDatabase? database,
    String folder = 'private',
    PrivateFileNativeIo? native,
  }) async {
    final selected = database ?? db;
    final directory = await Directory('${root.path}/$folder').create();
    final bootstrap = _SnapshotBootstrap();
    final admission = LocalDataWorkAdmissionBarrier(selected.localDataIdentity);
    final owner = await PrivateFileOperationOwner.acquire(
      identity: selected.localDataIdentity,
      admission: admission,
      exports: LocalDataExportOperationBarrier(),
      lockDirectory: directory,
    );
    addTearDown(owner.close);
    final manifest = PrivateFileManifest(
      database: selected,
      bootstrap: bootstrap,
      owner: owner,
    );
    final engine = ManifestPrivateFileStore(
      root: directory,
      manifest: manifest,
      nativeIo: native,
      envelope: PrivateFileEnvelope(
        keys: PrivateFileKeys(readRoot: (_) async => privateKey),
      ),
    );
    return (
      engine: engine,
      bootstrap: bootstrap,
      owner: owner,
      admission: admission,
    );
  }

  Future<void> publishPrivate(
    ManifestPrivateFileStore engine,
    String text, {
    String object = 'source',
    String mime = 'text/plain',
    PrivateWorkspaceScope mount = PrivateWorkspaceScope.home,
  }) async {
    final bytes = utf8.encode(text);
    if (mount == PrivateWorkspaceScope.project) {
      await db.customStatement(
        "INSERT OR REPLACE INTO app_data_migrations(migration_key,status) VALUES('workspace_project_files_v1','completed')",
      );
    }
    final expectation = await engine.captureWorkspacePublication(
      PrivateWorkspaceWrite(
        scope: mount,
        scopeId: mount == PrivateWorkspaceScope.home ? null : 1,
        fileUuid: privateUuid,
        path: 'snapshot.txt',
        mimeType: mime,
        kind: PrivateWorkspaceKind.document,
        actor: PrivateWorkspaceActor.user,
      ),
    );
    final candidate = await engine.prepareWorkspacePublication(
      PrivateFileBinding(
        owner: db.localDataIdentity,
        objectId: object,
        revision: 1,
        logicalLength: bytes.length,
      ),
      Stream.value(bytes),
      expectation: expectation,
    );
    await candidate.publish();
  }

  DriftWorkspaceFileStore privateAdapter(
    ManifestPrivateFileStore engine,
    _SnapshotBootstrap bootstrap, {
    WorkspaceTextReader reader = const WorkspaceTextReader(),
    WorkspaceStoragePaths? paths,
  }) => DriftWorkspaceFileStore(
    db,
    paths ?? WorkspaceStoragePaths(root),
    legacyProjects: store.legacyProjects,
    reader: reader,
    privateReader: engine.bindWorkspaceReader(
      database: db,
      secureStorage: bootstrap,
    ),
  );

  test(
    'physical snapshot captures coherent metadata bytes and explicit provenance',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      final entry = await store.writeText(
        scope,
        path,
        'physical λ𐐀',
        actor: actor,
      );
      final snapshot = await store.readByteSnapshot(
        scope,
        path,
        expectedFileUuid: entry.fileUuid,
        expectedRevision: entry.revision,
      );
      expect(snapshot.source, WorkspaceSnapshotSource.physicalVerified);
      expect(snapshot.entry.revision, entry.revision);
      expect(
        snapshot.entry.contentHash,
        sha256.convert(snapshot.bytes).toString(),
      );
      expect(utf8.decode(snapshot.bytes), 'physical λ𐐀');
      expect(() => snapshot.bytes[0] = 0, throwsUnsupportedError);
      expect(
        () => snapshot.bytes.buffer.asByteData().setUint8(0, 0),
        throwsUnsupportedError,
      );
    },
  );

  test(
    'physical selected history uses its own MIME hash size and writer',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeText(
        scope,
        path,
        'old',
        actor: WorkspaceActor.user,
        mimeType: 'text/markdown',
      );
      await store.writeText(
        scope,
        path,
        'newer text',
        actor: actor,
        mimeType: 'text/plain',
      );
      final snapshot = await store.readByteSnapshot(
        scope,
        path,
        historicalRevision: 1,
      );
      expect(snapshot.entry.revision, 1);
      expect(snapshot.headRevision, 2);
      expect(snapshot.entry.mimeType, 'text/markdown');
      expect(snapshot.entry.lastWriter, WorkspaceActor.user);
      expect(snapshot.entry.sizeBytes, 3);
      expect(utf8.decode(snapshot.bytes), 'old');
    },
  );

  test(
    'physical snapshot ignores correct cached text when actual bytes are corrupt',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeText(scope, path, 'original', actor: actor);
      await File(
        (await store.localPathFor(scope, path))!,
      ).writeAsString('tampered');
      await expectLater(
        store.readTextSnapshot(scope, path),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  test(
    'missing physical hash cannot promote cached text into verified snapshot',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeText(scope, path, 'cached', actor: actor);
      await db.customStatement('UPDATE workspace_files SET content_hash=NULL');
      await expectLater(
        store.readTextSnapshot(scope, path),
        throwsA(isA<WorkspaceException>()),
      );
      expect((await store.readText(scope, path)).text, 'cached');
    },
  );

  test(
    'selected physical revision cannot attach bytes to foreign UUID or revision',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeText(scope, path, 'value', actor: actor);
      await expectLater(
        store.readByteSnapshot(scope, path, expectedFileUuid: privateUuid),
        throwsA(isA<WorkspaceException>()),
      );
      await expectLater(
        store.readByteSnapshot(scope, path, expectedRevision: 2),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  test(
    'one bounded physical parse provides immutable 2000-line pages after rewrite',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      final content = List.generate(4500, (i) => 'original $i λ').join('\n');
      final entry = await store.writeText(scope, path, content, actor: actor);
      final reader = _SnapshotTextReader();
      final adapter = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: store.legacyProjects,
        reader: reader,
      );
      final snapshot = await adapter.readTextSnapshot(scope, path);
      await store.writeText(scope, path, 'replacement', actor: actor);
      expect(
        snapshot.page(limit: 2000).text,
        content.split('\n').take(2000).join('\n'),
      );
      final second = snapshot.page(offset: 2001, limit: 2000);
      expect(second.text, content.split('\n').skip(2000).take(2000).join('\n'));
      expect(second.entry.revision, entry.revision);
      expect(snapshot.page(offset: 4001, limit: 2000).endLine, 4500);
      expect(snapshot.totalLines, 4500);
      expect(reader.parses, 1);
      expect(
        () => snapshot.page(limit: 2001),
        throwsA(isA<WorkspaceException>()),
      );
      expect(
        () => snapshot.page(offset: 0),
        throwsA(isA<WorkspaceException>()),
      );
      expect(
        () => snapshot.page(
          checkCurrent: () => throw StateError('Synthetic stale reader'),
        ),
        throwsStateError,
      );
    },
  );

  for (final maximum in [-1, 25 * 1024 * 1024 + 1]) {
    test(
      'snapshot refuses invalid maximum $maximum before opening bytes',
      () async {
        final path = WorkspacePath.parse('/home/snapshot.txt');
        await store.writeText(scope, path, 'bounded', actor: actor);
        await expectLater(
          store.readByteSnapshot(scope, path, maxBytes: maximum),
          throwsA(isA<WorkspaceException>()),
        );
      },
    );
  }

  test(
    'empty snapshot accepts explicit zero maximum and consistent pure page',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeText(scope, path, '', actor: actor);
      final value = await store.readByteSnapshot(scope, path, maxBytes: 0);
      expect(value.bytes, isEmpty);
      final text = await store.readTextSnapshot(scope, path);
      expect(text.totalLines, 1);
      expect(text.page().text, '');
      expect(text.page(offset: 2).endLine, 1);
      expect(text.page(offset: 2).truncated, isFalse);
    },
  );

  test(
    'legacy project retains old API and gains verified repository snapshot',
    () async {
      final originalPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(
        p.join(root.absolute.path, 'support'),
      );
      AppDirectories.clearCache();
      addTearDown(() {
        PathProviderPlatform.instance = originalPaths;
        AppDirectories.clearCache();
      });
      final path = WorkspacePath.parse('/project/legacy.txt');
      await store.writeText(scope, path, 'legacy supported', actor: actor);
      expect((await store.readText(scope, path)).text, 'legacy supported');
      final snapshot = await store.readTextSnapshot(scope, path);
      final original = await store.stat(scope, path);
      expect(snapshot.source, WorkspaceSnapshotSource.physicalVerified);
      expect(snapshot.text, 'legacy supported');
      expect(snapshot.entry.fileUuid, original!.fileUuid);
      expect(snapshot.entry.revision, original.revision);
      expect(snapshot.entry.contentHash, original.contentHash);
      expect(snapshot.observedByteSha256, isNull);
    },
  );

  test(
    'DOCX and XLSX snapshot extraction occurs once across all requested pages',
    () async {
      const documents = AgentDocumentService();
      final docx = await documents.buildDocx(
        fileName: 'note.docx',
        content: 'First line\nSecond line',
      );
      final xlsx = await documents.buildXlsx(
        fileName: 'table.xlsx',
        rows: const [
          ['Region'],
          ['North'],
        ],
      );
      final reader = _SnapshotTextReader();
      final adapter = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: store.legacyProjects,
        reader: reader,
      );
      await store.writeBytes(
        scope,
        WorkspacePath.parse('/chat/note.docx'),
        Uint8List.fromList(docx.bytes),
        mimeType: docx.mimeType,
        actor: actor,
      );
      final first = await adapter.readTextSnapshot(
        scope,
        WorkspacePath.parse('/chat/note.docx'),
      );
      expect(first.page(limit: 1).text, contains('First line'));
      expect(first.page(offset: 2, limit: 1).text, contains('Second line'));
      expect(reader.parses, 1);
      await store.writeBytes(
        scope,
        WorkspacePath.parse('/chat/table.xlsx'),
        Uint8List.fromList(xlsx.bytes),
        mimeType: xlsx.mimeType,
        actor: actor,
      );
      final second = await adapter.readTextSnapshot(
        scope,
        WorkspacePath.parse('/chat/table.xlsx'),
      );
      expect(second.text, contains('North'));
      second.page(limit: 1);
      second.page(offset: 2, limit: 1);
      expect(reader.parses, 2);
    },
  );

  test(
    'snapshot text cannot decode invalid UTF8 or embedded NUL as ordinary text',
    () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeBytes(
        scope,
        path,
        Uint8List.fromList([0xff]),
        actor: actor,
        mimeType: 'text/plain',
      );
      await expectLater(
        store.readTextSnapshot(scope, path),
        throwsA(isA<WorkspaceException>()),
      );
      await store.writeBytes(
        scope,
        path,
        Uint8List.fromList([65, 0, 66]),
        actor: actor,
        mimeType: 'text/plain',
      );
      await expectLater(
        store.readTextSnapshot(scope, path),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  for (final mount in PrivateWorkspaceScope.values) {
    test(
      'private ${mount.name} snapshot authenticates before extraction and preserves scope',
      () async {
        final fixture = await privateEngine();
        await publishPrivate(
          fixture.engine,
          'actual private λ𐐀',
          mount: mount,
        );
        final adapter = privateAdapter(fixture.engine, fixture.bootstrap);
        final path = WorkspacePath.parse('/${mount.name}/snapshot.txt');
        final snapshot = await adapter.readTextSnapshot(scope, path);
        expect(snapshot.source, WorkspaceSnapshotSource.privateAuthenticated);
        expect(snapshot.entry.fileUuid, privateUuid);
        expect(
          snapshot.entry.contentHash,
          sha256.convert(utf8.encode(snapshot.text)).toString(),
        );
        expect(snapshot.page().text, 'actual private λ𐐀');
        expect(fixture.bootstrap.journal, isNull);
        expect(fixture.owner.hasRetainedNativeHandles, isFalse);
      },
    );
  }

  test(
    'private read APIs and search use actual source rather than plaintext cache',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'actual private source');
      await db.customStatement(
        "UPDATE workspace_files SET extracted_text='forged cached text'",
      );
      final adapter = privateAdapter(fixture.engine, fixture.bootstrap);
      final path = WorkspacePath.parse('/home/snapshot.txt');
      expect(
        (await adapter.readText(scope, path)).text,
        'actual private source',
      );
      expect(
        utf8.decode(await adapter.readBytes(scope, path)),
        'actual private source',
      );
      final hits = await adapter.search(
        scope,
        WorkspaceSearchQuery(root: path, pattern: 'actual'),
      );
      expect(hits.single.preview, 'actual private source');
      expect(
        await adapter.search(
          scope,
          WorkspaceSearchQuery(root: path, pattern: 'forged'),
        ),
        isEmpty,
      );
      await expectLater(
        adapter.localPathFor(scope, path),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  test(
    'cached private pages use authenticated text once per revision',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'first\nold private');
      await db.customStatement(
        "UPDATE workspace_files SET extracted_text='forged preview'",
      );
      final reader = _SnapshotTextReader();
      final adapter = privateAdapter(
        fixture.engine,
        fixture.bootstrap,
        reader: reader,
      );
      final cache = FileTextSliceCache();
      final path = WorkspacePath.parse('/home/snapshot.txt');
      expect(
        (await adapter.readText(scope, path, cache: cache, limit: 1)).text,
        'first',
      );
      expect(
        (await adapter.readText(scope, path, cache: cache, offset: 2)).text,
        'old private',
      );
      expect(reader.parses, 1);
      await publishPrivate(
        fixture.engine,
        'first\nnew private',
        object: 'next',
      );
      expect(
        (await adapter.readText(scope, path, cache: cache, offset: 2)).text,
        'new private',
      );
      expect(reader.parses, 2);
    },
  );

  test(
    'private selected history uses authenticated immutable source after replacement',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(
        fixture.engine,
        'old private',
        mime: 'text/markdown',
      );
      await publishPrivate(
        fixture.engine,
        'new private',
        object: 'replacement',
      );
      final adapter = privateAdapter(fixture.engine, fixture.bootstrap);
      final path = WorkspacePath.parse('/home/snapshot.txt');
      final snapshot = await adapter.readTextSnapshot(
        scope,
        path,
        historicalRevision: 1,
      );
      expect(snapshot.entry.revision, 1);
      expect(snapshot.headRevision, 2);
      expect(snapshot.entry.mimeType, 'text/markdown');
      expect(snapshot.text, 'old private');
      expect(
        utf8.decode(await adapter.readRevision(scope, path, 1)),
        'old private',
      );
    },
  );

  test(
    'private good cache cannot bypass corrupted authenticated ciphertext',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'correct cache');
      await db.customStatement(
        "UPDATE workspace_files SET extracted_text='correct cache'",
      );
      final file = File('${root.path}/private/guest.source.1.ucpf');
      final bytes = await file.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes, flush: true);
      final reader = _SnapshotTextReader();
      final adapter = privateAdapter(
        fixture.engine,
        fixture.bootstrap,
        reader: reader,
      );
      await expectLater(
        adapter.readTextSnapshot(
          scope,
          WorkspacePath.parse('/home/snapshot.txt'),
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(reader.parses, 0);
      expect(fixture.bootstrap.journal, isNull);
    },
  );

  test(
    'private oversized cache is not hydrated before actual source authentication',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'small authentic source');
      await db.customStatement(
        "UPDATE workspace_files SET extracted_text=replace(hex(zeroblob(14000000)),'0','x')",
      );
      final adapter = privateAdapter(fixture.engine, fixture.bootstrap);
      expect(
        (await adapter.readText(
          scope,
          WorkspacePath.parse('/home/snapshot.txt'),
        )).text,
        'small authentic source',
      );
    },
  );

  test(
    'private snapshot cannot publish while actual native close is held',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'held source');
      final readEntered = Completer<void>();
      final readRelease = Completer<void>();
      final manifest = PrivateFileManifest(
        database: db,
        bootstrap: fixture.bootstrap,
        owner: fixture.owner,
      );
      final reader = ManifestPrivateFileStore(
        root: Directory('${root.path}/private'),
        manifest: manifest,
        envelope: PrivateFileEnvelope(
          keys: PrivateFileKeys(readRoot: (_) async => privateKey),
        ),
        nativeIo: PrivateFileNativeIo(
          open: (file, mode) async => _SnapshotCloseCalls(
            await file.open(mode: mode),
            readEntered,
            readRelease,
          ),
        ),
      );
      final adapter = privateAdapter(reader, fixture.bootstrap);
      var published = false;
      final work = adapter
          .readTextSnapshot(scope, WorkspacePath.parse('/home/snapshot.txt'))
          .then((value) {
            published = true;
            return value;
          });
      await readEntered.future;
      try {
        expect(published, isFalse);
        expect(fixture.bootstrap.journal, isNotNull);
        expect(
          (await db
                  .customSelect(
                    "SELECT COUNT(*) n FROM private_file_leases WHERE state!='closed'",
                  )
                  .getSingle())
              .read<int>('n'),
          1,
        );
        readRelease.complete();
        expect((await work).text, 'held source');
        expect(fixture.bootstrap.journal, isNull);
      } finally {
        if (!readRelease.isCompleted) {
          readRelease.complete();
        }
        await work;
      }
    },
  );

  test(
    'private parse holds original partition work until cancellation actually joins',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'parse source');
      final entered = Completer<void>();
      final release = Completer<void>();
      final reader = _SnapshotTextReader()
        ..onParse = () {
          entered.complete();
          return release.future;
        };
      final paths = WorkspaceStoragePaths(
        root,
        identity: db.localDataIdentity,
        admission: fixture.admission,
      );
      final adapter = privateAdapter(
        fixture.engine,
        fixture.bootstrap,
        reader: reader,
        paths: paths,
      );
      final observed = expectLater(
        adapter.readTextSnapshot(
          scope,
          WorkspacePath.parse('/home/snapshot.txt'),
        ),
        throwsA(isA<Exception>()),
      );
      await entered.future;
      var closed = false;
      final closing = fixture.admission.closeAndWait().then(
        (_) => closed = true,
      );
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(
          fixture.bootstrap.journal,
          isNull,
        ); // Actual native input already joined.
        release.complete();
        await observed;
        await closing;
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await observed;
        await closing;
      }
    },
  );

  for (final tag in [
    'private-file:v2:future',
    'PRIVATE-FILE:v1:ref',
    ' private-file:v1:ref',
    'private-file:v1:../ref',
  ]) {
    test('reserved private locator $tag never uses native fallback', () async {
      final path = WorkspacePath.parse('/home/snapshot.txt');
      await store.writeText(scope, path, 'ordinary', actor: actor);
      await db.customStatement('UPDATE workspace_files SET storage_path=?', [
        tag,
      ]);
      await expectLater(
        store.readByteSnapshot(scope, path),
        throwsA(isA<PrivateFileException>()),
      );
      await expectLater(
        store.readText(scope, path),
        throwsA(isA<PrivateFileException>()),
      );
      await expectLater(
        store.localPathFor(scope, path),
        throwsA(isA<PrivateFileException>()),
      );
    });
  }

  test(
    'foreign same-namespace binder cannot read through original adapter database',
    () async {
      final actual = await privateEngine();
      await publishPrivate(actual.engine, 'original account source');
      final foreignDb = createTestDatabase();
      addTearDown(foreignDb.close);
      var foreignOpens = 0;
      final foreign = await privateEngine(
        database: foreignDb,
        folder: 'foreign',
        native: PrivateFileNativeIo(
          open: (file, mode) async {
            foreignOpens++;
            return PrivateFileNativeCalls(await file.open(mode: mode));
          },
        ),
      );
      await publishPrivate(foreign.engine, 'different same-namespace source');
      foreignOpens = 0;
      final adapter = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: store.legacyProjects,
        privateReader: foreign.engine.bindWorkspaceReader(
          database: foreignDb,
          secureStorage: foreign.bootstrap,
        ),
      );
      await expectLater(
        adapter.readByteSnapshot(
          scope,
          WorkspacePath.parse('/home/snapshot.txt'),
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(foreignOpens, 0);
      expect(actual.bootstrap.journal, isNull);
      expect(foreign.bootstrap.journal, isNull);
    },
  );

  test(
    'valid private locator without captured reader is categorically unavailable',
    () async {
      final fixture = await privateEngine();
      await publishPrivate(fixture.engine, 'private');
      await expectLater(
        store.readByteSnapshot(
          scope,
          WorkspacePath.parse('/home/snapshot.txt'),
        ),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  test(
    'admission drains workspace row transaction after blob publication',
    () async {
      final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final paths = _HeldWorkspaceStorage(
        root,
        identity: db.localDataIdentity,
        admission: admission,
      );
      final owned = DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: store.legacyProjects,
      );
      final writing = owned.writeText(
        scope,
        WorkspacePath.parse('/home/admitted.txt'),
        'private',
        actor: actor,
      );
      await paths.published.future;
      var idle = false;
      final closed = admission.closeAndWait().then((_) => idle = true);
      await Future<void>.delayed(Duration.zero);
      expect(idle, isFalse);
      paths.commit.complete();
      await writing;
      await closed;
      expect(
        (await db.select(db.workspaceFiles).get()).single.path,
        'admitted.txt',
      );
      await expectLater(
        owned.writeText(
          scope,
          WorkspacePath.parse('/home/stale.txt'),
          'stale',
          actor: actor,
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
    },
  );

  test('store rejects unavailable mounts and root writes', () async {
    expect(
      () => store.writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/chat/a'),
        'x',
        actor: actor,
      ),
      throwsA(
        isA<WorkspaceException>().having(
          (e) => e.errorCode,
          'code',
          AppErrorCode.workspaceMountUnavailable,
        ),
      ),
    );
    expect(
      () => store.writeText(
        scope,
        const WorkspacePath.root(WorkspaceMount.chat),
        'x',
        actor: actor,
      ),
      throwsA(
        isA<WorkspaceException>().having(
          (e) => e.errorCode,
          'code',
          AppErrorCode.workspaceIsDirectory,
        ),
      ),
    );
    expect(WorkspacePath.tryParse('/chat/../home/secret'), isNull);
  });

  test(
    'writes immutable revisions, rejects stale edits, and tombstones',
    () async {
      final path = WorkspacePath.parse('/chat/notes/a.txt');
      final first = await store.writeText(scope, path, 'one', actor: actor);
      final second = await store.writeText(
        scope,
        path,
        'two',
        actor: actor,
        expectedRevision: first.revision,
      );
      expect(second.revision, 2);
      expect(
        await store.readRevision(scope, path, 1),
        Uint8List.fromList('one'.codeUnits),
      );
      expect((await store.revisions(scope, path)).length, 2);
      expect(
        () => store.writeText(
          scope,
          path,
          'stale',
          actor: actor,
          expectedRevision: 1,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'code',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect(await store.delete(scope, path, actor: actor), isTrue);
      expect(await store.stat(scope, path), isNull);
      expect(await store.delete(scope, path, actor: actor), isFalse);
    },
  );

  test('a deletion stamps the edit time sync settles conflicts by', () async {
    const home = WorkspaceScopeBinding();
    final path = WorkspacePath.parse('/home/notes.md');
    await store.writeText(home, path, 'notes', actor: actor);
    final before = DateTime.utc(2020);
    await db
        .update(db.workspaceFiles)
        .write(WorkspaceFilesCompanion(updatedAt: Value(before)));

    await store.delete(home, path, actor: actor);

    final row = await db.select(db.workspaceFiles).getSingle();
    expect(row.isDeleted, isTrue);
    expect(row.pendingSync, isTrue);
    expect(row.updatedAt.isAfter(before), isTrue);
  });

  test('paginates text and searches content and file globs', () async {
    await store.writeText(
      scope,
      WorkspacePath.parse('/chat/a.md'),
      'alpha\nbeta\nalpha',
      actor: actor,
    );
    await store.writeText(
      scope,
      WorkspacePath.parse('/chat/b.csv'),
      'alpha,beta',
      actor: actor,
    );
    final page = await store.readText(
      scope,
      WorkspacePath.parse('/chat/a.md'),
      offset: 2,
      limit: 1,
    );
    expect(page.text, 'beta');
    expect(page.truncated, isTrue);
    final content = await store.search(
      scope,
      const WorkspaceSearchQuery(
        root: WorkspacePath.root(WorkspaceMount.chat),
        pattern: 'alpha',
        fileGlob: '*.md',
        limit: 1,
        offset: 1,
      ),
    );
    expect(content.single.line, 3);
    final files = await store.search(
      scope,
      const WorkspaceSearchQuery(
        root: WorkspacePath.root(WorkspaceMount.chat),
        pattern: '*.csv',
        target: WorkspaceSearchTarget.files,
      ),
    );
    expect(files.single.path.display, '/chat/b.csv');
    final oneFile = await store.search(
      scope,
      WorkspaceSearchQuery(
        root: WorkspacePath.parse('/chat/a.md'),
        pattern: 'beta',
        contextLines: 1,
      ),
    );
    expect(oneFile.single.preview, 'alpha\nbeta\nalpha');
  });

  test('runtime context files read past the 2000-line page limit', () async {
    final path = WorkspacePath.parse('/home/SOUL.md');
    final content = List.generate(2105, (index) => 'line $index').join('\n');
    await store.writeText(
      const WorkspaceScopeBinding(),
      path,
      content,
      actor: actor,
    );
    expect(
      await readRuntimeContextFile(store, const WorkspaceScopeBinding(), path),
      content,
    );
  });

  test('chat cleanup removes only that chat physical blobs', () async {
    final chat = WorkspacePath.parse('/chat/a.txt');
    final home = WorkspacePath.parse('/home/a.txt');
    await store.writeText(scope, chat, 'chat', actor: actor);
    await store.writeText(scope, home, 'home', actor: actor);
    final chatPath = await store.localPathFor(scope, chat);
    final homePath = await store.localPathFor(scope, home);
    final repository = ConversationRepositoryImpl(
      db,
      null,
      null,
      () async => store.storage,
    );
    await repository.deleteConversation(1);
    await repository.fileCleanupSettled;
    expect(await File(chatPath!).exists(), isFalse);
    expect(await File(homePath!).exists(), isTrue);
  });

  test(
    'committed chat deletion retains and logs failed native cleanup',
    () async {
      final path = WorkspacePath.parse('/chat/retire.txt');
      await store.writeText(scope, path, 'private-canary', actor: actor);
      final absolute = (await store.localPathFor(scope, path))!;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final repository = ConversationRepositoryImpl(db, null, null, () async {
        throw const FileSystemException('private-canary');
      });
      await repository.deleteConversation(1);
      await repository.fileCleanupSettled;
      expect(await db.select(db.conversations).get(), isEmpty);
      expect(await db.select(db.workspaceFiles).get(), isEmpty);
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      expect(await File(absolute).exists(), isTrue);
      expect(
        lines.join('\n'),
        allOf(
          contains('event=sync.local_orphan_cleanup.degraded'),
          contains('errorRuntimeType=FileSystemException'),
          contains('errorCode=async_read_failed'),
          isNot(contains('private-canary')),
        ),
      );
      await deleteRetiredWorkspaceCleanupIntents(
        db,
        storage: store.storage,
        requireCurrent: () {},
      );
      expect(await File(absolute).exists(), isFalse);
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);
    },
  );

  group('forgetOlderRevisions', () {
    const home = WorkspaceScopeBinding();
    final archive = WorkspacePath.parse('/home/memory-archive.md');
    final other = WorkspacePath.parse('/home/notes.md');

    Future<void> write(WorkspacePath path, String text) async {
      final entry = await store.stat(home, path);
      await store.writeText(
        home,
        path,
        text,
        actor: actor,
        expectedRevision: entry?.revision,
      );
    }

    Future<String> blobText() async => [
      for (final entity in root.listSync(recursive: true))
        if (entity is File) await entity.readAsString(),
    ].join('\n');

    test(
      'failed arbitrary revision cleanup survives a rehydrated store',
      () async {
        await write(other, 'forgotten bytes');
        await write(other, 'retained bytes');
        final row = await db.select(db.workspaceFiles).getSingle();
        final revisions = await db.select(db.workspaceFileRevisions).get();
        final old = revisions.firstWhere((r) => r.revisionNumber == 1);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        expect(
          await forgetWorkspaceRevisions(
            db,
            _DeniedHistoryCleanup(root),
            row.id,
            keepRevision: 2,
          ),
          1,
        );
        expect(
          (await db.select(db.localFileCleanupIntents).getSingle())
              .relativePath,
          old.storagePath,
        );
        expect(
          lines.join('\n'),
          contains('event=sync.local_orphan_cleanup.degraded'),
        );
        expect(lines.join('\n'), isNot(contains('forgotten bytes')));
        final rehydrated = WorkspaceStoragePaths(root)
          ..bindPublicationDatabase(db);
        await rehydrated.reclaimForgottenRevisions(
          now: () => DateTime.now().add(const Duration(hours: 1)),
        );
        expect(await db.select(db.localFileCleanupIntents).get(), isEmpty);
        expect(
          await File(rehydrated.absolute(old.storagePath)).exists(),
          false,
        );
        expect(await blobText(), contains('retained bytes'));
      },
    );

    test('keeps only the current revision, rows and bytes', () async {
      await write(archive, 'first secret');
      await write(archive, 'second secret');
      await write(archive, 'kept');
      await write(other, 'other v1');
      await write(other, 'other v2');

      expect(await store.forgetOlderRevisions(home, archive), 2);

      final revisions = await store.revisions(home, archive);
      expect(revisions.map((r) => r.revision), [3]);
      await expectLater(
        store.readRevision(home, archive, 1),
        throwsA(isA<WorkspaceException>()),
      );
      expect(
        String.fromCharCodes(await store.readBytes(home, archive)),
        'kept',
      );
      final text = await blobText();
      expect(text, isNot(contains('secret')));
      // Other files keep their history.
      expect(await store.revisions(home, other), hasLength(2));
      expect(text, contains('other v1'));
      // Later edits number on from the current revision.
      await write(archive, 'next');
      expect((await store.revisions(home, archive)).map((r) => r.revision), [
        3,
        4,
      ]);
    });

    test('forgets every revision and the text of a deleted file at the '
        'path', () async {
      await write(archive, 'deleted secret');
      await write(archive, 'another secret');
      await store.delete(home, archive, actor: actor);

      expect(await store.forgetOlderRevisions(home, archive), 2);

      final row = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.path.equals('memory-archive.md'))).getSingle();
      expect(row.isDeleted, isTrue);
      expect(row.extractedText, isNull);
      expect(row.storagePath, 'unavailable/file-${row.id}');
      expect(await db.select(db.workspaceFileRevisions).get(), isEmpty);
      expect(await blobText(), isNot(contains('secret')));
      expect(await store.forgetOlderRevisions(home, archive), 0);
    });
  });

  test(
    'rehydrated history cleanup preserves bytes owned by another live alias',
    () async {
      const home = WorkspaceScopeBinding();
      final deleted = WorkspacePath.parse('/home/deleted.md');
      final kept = WorkspacePath.parse('/home/shared.md');
      await store.writeText(home, deleted, 'shared owned bytes', actor: actor);
      await store.writeText(home, kept, 'replace this alias', actor: actor);
      final original = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.path.equals(deleted.relative))).getSingle();
      final survivor = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.path.equals(kept.relative))).getSingle();
      await db.transaction(() async {
        await (db.update(
          db.workspaceFiles,
        )..where((t) => t.id.equals(survivor.id))).write(
          WorkspaceFilesCompanion(
            storagePath: Value(original.storagePath),
            sizeBytes: Value(original.sizeBytes),
            contentHash: Value(original.contentHash),
            extractedText: Value(original.extractedText),
          ),
        );
        await (db.update(
          db.workspaceFileRevisions,
        )..where((t) => t.fileId.equals(survivor.id))).write(
          WorkspaceFileRevisionsCompanion(
            storagePath: Value(original.storagePath),
            sizeBytes: Value(original.sizeBytes),
            contentHash: Value(original.contentHash),
          ),
        );
      });
      await store.delete(home, deleted, actor: actor);
      final restored = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: store.legacyProjects,
      );
      expect(await restored.forgetOlderRevisions(home, deleted), 1);
      expect(
        String.fromCharCodes(await store.readBytes(home, kept)),
        'shared owned bytes',
      );
      await expectLater(
        restored.storage.discard(original.storagePath),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
    },
  );

  test('extracts DOCX and XLSX text from opaque revision blobs', () async {
    const documents = AgentDocumentService();
    final docx = await documents.buildDocx(
      fileName: 'note.docx',
      content: 'First line\nSecond line',
    );
    await store.writeBytes(
      scope,
      WorkspacePath.parse('/chat/note.docx'),
      Uint8List.fromList(docx.bytes),
      mimeType: docx.mimeType,
      actor: actor,
    );
    final docxPage = await store.readText(
      scope,
      WorkspacePath.parse('/chat/note.docx'),
    );
    expect(docxPage.text, contains('First line'));

    final xlsx = await documents.buildXlsx(
      fileName: 'table.xlsx',
      rows: const [
        ['Region'],
        ['North'],
      ],
    );
    await store.writeBytes(
      scope,
      WorkspacePath.parse('/chat/table.xlsx'),
      Uint8List.fromList(xlsx.bytes),
      mimeType: xlsx.mimeType,
      actor: actor,
    );
    final xlsxPage = await store.readText(
      scope,
      WorkspacePath.parse('/chat/table.xlsx'),
    );
    expect(xlsxPage.text, contains('North'));
  });

  test(
    'legacy project mount follows ProjectRepository revisions and moves',
    () async {
      final originalPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(
        p.join(root.absolute.path, 'support'),
      );
      AppDirectories.clearCache();
      addTearDown(() {
        PathProviderPlatform.instance = originalPaths;
        AppDirectories.clearCache();
      });
      final path = WorkspacePath.parse('/project/a.txt');
      final first = await store.writeText(scope, path, 'project', actor: actor);
      expect(first.revision, 1);
      final repository = ProjectRepository(store.db);
      final rows = await repository.getFiles(1);
      expect(rows.single.fileName, 'a.txt');
      final second = await store.writeText(
        scope,
        path,
        'updated',
        actor: actor,
        expectedRevision: first.revision,
      );
      expect(second.revision, rows.single.currentRevision + 1);
      expect((await store.readText(scope, path)).text, 'updated');
      final moved = await store.move(
        scope,
        path,
        WorkspacePath.parse('/project/b.txt'),
        actor: actor,
      );
      expect(moved.path.display, '/project/b.txt');
      expect((await repository.getFiles(1)).single.fileName, 'b.txt');
    },
  );

  test('migrated project pointer reads the same old physical bytes', () async {
    final originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(
      p.join(root.absolute.path, 'support'),
    );
    AppDirectories.clearCache();
    addTearDown(() {
      PathProviderPlatform.instance = originalPaths;
      AppDirectories.clearCache();
    });
    final path = WorkspacePath.parse('/project/old.txt');
    await store.writeText(scope, path, 'kept bytes', actor: actor);
    await migrateToV58(store.db.createMigrator(), store.db);
    await store.db.customStatement(
      "INSERT INTO app_data_migrations (migration_key,status) "
      "VALUES ('workspace_project_files_v1','completed')",
    );
    expect((await store.readText(scope, path)).text, 'kept bytes');
    expect(
      await store.readRevision(scope, path, 1),
      Uint8List.fromList('kept bytes'.codeUnits),
    );
  });

  test('run bridge exports and imports the same bytes', () async {
    final originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(
      p.join(root.absolute.path, 'support'),
    );
    AppDirectories.clearCache();
    addTearDown(() {
      PathProviderPlatform.instance = originalPaths;
      AppDirectories.clearCache();
    });
    await store.db.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status,sync_id) "
      "VALUES (1,'run','query','running','run-1')",
    );
    final run = await store.db.select(store.db.agentRuns).getSingle();
    final source = WorkspacePath.parse('/chat/a.txt');
    await store.writeText(scope, source, 'same bytes', actor: actor);
    final bridge = RunWorkspaceBridge(
      runFiles: AgentWorkspaceRepository(store.db),
      store: store,
    );
    final id = await bridge.exportToRun(run: run, scope: scope, path: source);
    final imported = await bridge.importFromRun(
      run: run,
      runFileIds: [id],
      scope: scope,
      targetDir: WorkspacePath.parse('/chat/imported'),
      actor: actor,
    );
    expect(imported.single.path.display, '/chat/imported/a.txt');
    expect(
      (await store.readText(scope, imported.single.path)).text,
      'same bytes',
    );
    final again = await bridge.importFromRun(
      run: run,
      runFileIds: [id],
      scope: scope,
      targetDir: WorkspacePath.parse('/chat/imported'),
      actor: actor,
    );
    expect(again.single.path.display, '/chat/imported/a (1).txt');
    expect((await store.revisions(scope, imported.single.path)).length, 1);
  });

  group('after the /project switch', () {
    setUp(() async {
      final originalPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(
        p.join(root.absolute.path, 'support'),
      );
      AppDirectories.clearCache();
      addTearDown(() {
        PathProviderPlatform.instance = originalPaths;
        AppDirectories.clearCache();
      });
      await store.db.customStatement(
        'INSERT INTO app_data_migrations (migration_key,status) '
        "VALUES ('workspace_project_files_v1','completed')",
      );
    });

    test('moving a v58 vault pointer copies its bytes before queueing '
        'sync', () async {
      final db = store.db;
      final vault = await AppDirectories.getProjectVaultDirectory(
        'project-1',
        identity: db.localDataIdentity,
      );
      final legacy = File(p.join(vault.path, 'old.txt'))
        ..writeAsStringSync('vault bytes');
      await db
          .into(db.projectFiles)
          .insert(
            ProjectFilesCompanion.insert(
              projectId: 1,
              filePath: legacy.path,
              fileName: 'old.txt',
              kind: ProjectFileKind.document,
              fileSize: legacy.lengthSync(),
              contentHash: Value(
                sha256.convert(legacy.readAsBytesSync()).toString(),
              ),
              syncId: const Value('legacy-old'),
            ),
          );
      await mapLegacyProjectFiles(db);
      final pointer = await db.select(db.workspaceFiles).getSingle();
      expect(pointer.storagePath, legacy.path);
      final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final paths = WorkspaceStoragePaths(
        store.storage.root,
        identity: db.localDataIdentity,
        admission: admission,
      );
      store = DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: store.legacyProjects,
      );
      await store.writeText(
        scope,
        WorkspacePath.parse('/home/warmup.txt'),
        'bind publication ownership',
        actor: actor,
      );

      final occupied = WorkspacePath.parse('/project/taken.txt');
      await store.writeText(scope, occupied, 'occupied', actor: actor);
      final before = await root
          .list(recursive: true)
          .where((e) => e is File)
          .length;
      await expectLater(
        store.move(
          scope,
          WorkspacePath.parse('/project/old.txt'),
          occupied,
          actor: actor,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        await root.list(recursive: true).where((e) => e is File).length,
        before,
      );
      expect(legacy.readAsStringSync(), 'vault bytes');

      await store.move(
        scope,
        WorkspacePath.parse('/project/old.txt'),
        WorkspacePath.parse('/project/new.txt'),
        actor: actor,
      );

      // Sync resolves only store-relative locators; an absolute one would
      // throw in the upload and stall every later row.
      final moved = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.id.equals(pointer.id))).getSingle();
      expect(moved.pendingSync, isTrue);
      expect(p.isAbsolute(moved.storagePath), isFalse);
      final bytes = File(
        store.storage.absolute(moved.storagePath),
      ).readAsBytesSync();
      expect(bytes.length, moved.sizeBytes);
      expect(sha256.convert(bytes).toString(), moved.contentHash);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        (await store.readText(
          scope,
          WorkspacePath.parse('/project/new.txt'),
        )).text,
        'vault bytes',
      );
      await admission.closeAndWait().timeout(const Duration(seconds: 5));
    });

    test('agent writes, edits and deletes under /project show in the '
        'Files tab listing', () async {
      // The Files tab lists `store.watch`, which re-emits `store.list`; the
      // old ProjectFilesSheet only redirects there.
      final root = WorkspacePath.parse('/project');
      Future<List<String>> listed() async => [
        for (final entry in await store.list(scope, root)) entry.path.name,
      ];
      final path = WorkspacePath.parse('/project/plan.md');
      final first = await store.writeText(scope, path, 'v1', actor: actor);
      expect(await listed(), ['plan.md']);
      final edited = await store.writeText(
        scope,
        path,
        'v2',
        actor: actor,
        expectedRevision: first.revision,
      );
      expect((await store.list(scope, root)).single.revision, edited.revision);
      await store.delete(scope, path, actor: actor);
      expect(await listed(), isEmpty);
    });
  });
}
