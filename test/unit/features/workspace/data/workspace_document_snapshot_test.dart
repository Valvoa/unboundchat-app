// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

class _Bootstrap extends SecureStorageService {
  String? journal;
  @override
  Future<String?> readPrivateFileBootstrap() async => journal;
  @override
  Future<void> writePrivateFileBootstrap(String value) async => journal = value;
  @override
  Future<void> deletePrivateFileBootstrap() async => journal = null;
}

/// Synthetic parser observes only already captured immutable source bytes.
class SnapshotPdfBackend implements AgentPdfTextBackend {
  int calls = 0;
  FixedPdfCategory category = FixedPdfCategory.complete;
  String text = 'original text';
  final List<Uint8List> inputs = [];
  Future<FixedPdfResult> Function(FixedPdfRequest)? action;
  @override
  Future<FixedPdfResult> readPdfText(FixedPdfRequest request) async {
    calls++;
    inputs.add(request.bytes);
    request.checkCurrent?.call();
    return action != null
        ? action!(request)
        : FixedPdfResult(category, text: text);
  }
}

/// Real native SQLite and physical/private source fixture, never activated globally.
class DocumentSnapshotFixture {
  late Directory root;
  late AppDatabase db;
  late LocalDataWorkAdmissionBarrier admission;
  late WorkspaceStoragePaths storage;
  late ProjectRepository repository;
  late DriftWorkspaceFileStore files;
  late PathProviderPlatform previousPaths;
  final pdf = SnapshotPdfBackend();
  final privateOwners = <PrivateFileOperationOwner>[];
  static const scope = WorkspaceScopeBinding(projectId: 1, conversationId: 1);
  static const actor = WorkspaceActor.user;
  Future<void> open({
    AgentDocumentService documents = const AgentDocumentService(),
  }) async {
    root = await Directory.systemTemp.createTemp(
      'workspace-document-snapshot-',
    );
    db = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/source.sqlite')),
    );
    await db.customStatement("INSERT INTO projects(name) VALUES('project')");
    await db.customStatement("INSERT INTO conversations(title) VALUES('chat')");
    previousPaths = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root);
    admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
    final blobs = await Directory('${root.path}/blobs').create();
    storage = WorkspaceStoragePaths(
      blobs,
      identity: db.localDataIdentity,
      admission: admission,
    );
    repository = ProjectRepository(db, workspaceStorage: () async => storage);
    files = DriftWorkspaceFileStore(
      db,
      storage,
      reader: WorkspaceTextReader(documents: documents, pdfBackend: pdf),
      legacyProjects: LegacyProjectMountBackend(repository),
    );
  }

  Future<void> close() async {
    for (final owner in privateOwners) {
      await owner.close();
    }
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await root.delete(recursive: true);
  }

  Future<void> write(String path, List<int> bytes) => files
      .writeBytes(
        scope,
        WorkspacePath.parse(path),
        Uint8List.fromList(bytes),
        mimeType: path.endsWith('.pdf')
            ? 'application/pdf'
            : path.endsWith('.pptx')
            ? 'application/vnd.openxmlformats-officedocument.presentationml.presentation'
            : 'text/plain',
        actor: actor,
      )
      .then<void>((_) {});

  Future<void> preview(String path, String text) => db.customStatement(
    'UPDATE workspace_files SET extracted_text=? WHERE path=?',
    [text, WorkspacePath.parse(path).relative],
  );

  Future<void> legacy(
    String name, {
    required bool mapped,
    required bool hashed,
    String preview = 'authored preview',
    List<int> bytes = const [65, 0, 66],
  }) async {
    final vault = await AppDirectories.getProjectVaultsDirectory(
      identity: db.localDataIdentity,
    );
    final source = File('${vault.path}/owned/$name');
    await source.parent.create(recursive: true);
    await source.writeAsBytes(bytes);
    final hash = hashed ? sha256.convert(bytes).toString() : null;
    final id = await db
        .into(db.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: 1,
            filePath: source.path,
            fileName: name,
            kind: ProjectFileKind.document,
            fileSize: bytes.length,
            contentHash: Value(hash),
            syncId: const Value('legacy-public-uuid'),
            extractedText: Value(preview),
          ),
        );
    if (mapped) {
      await db.customStatement(
        "INSERT INTO app_data_migrations(migration_key,status) VALUES('workspace_project_files_v1','completed')",
      );
      await db
          .into(db.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: '10000000-0000-4000-8000-000000000001',
              scope: 'project',
              projectId: const Value(1),
              path: name,
              name: name,
              kind: 'document',
              storagePath: source.path,
              sizeBytes: bytes.length,
              contentHash: Value(hash),
              extractedText: Value(preview),
              origin: 'user',
              legacyProjectFileId: Value(id),
            ),
          );
    }
  }

  Future<({DriftWorkspaceFileStore adapter, File ciphertext})> privatePdf(
    List<int> bytes,
  ) async {
    final directory = await Directory('${root.path}/private').create();
    final bootstrap = _Bootstrap();
    final owner = await PrivateFileOperationOwner.acquire(
      identity: db.localDataIdentity,
      admission: admission,
      exports: LocalDataExportOperationBarrier(),
      lockDirectory: directory,
    );
    privateOwners.add(owner);
    final engine = ManifestPrivateFileStore(
      root: directory,
      manifest: PrivateFileManifest(
        database: db,
        bootstrap: bootstrap,
        owner: owner,
      ),
      envelope: PrivateFileEnvelope(
        keys: PrivateFileKeys(readRoot: (_) async => '1' * 64),
      ),
    );
    final expectation = await engine.captureWorkspacePublication(
      PrivateWorkspaceWrite(
        scope: PrivateWorkspaceScope.home,
        scopeId: null,
        fileUuid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        path: 'private.pdf',
        mimeType: 'application/pdf',
        kind: PrivateWorkspaceKind.document,
        actor: PrivateWorkspaceActor.user,
      ),
    );
    final candidate = await engine.prepareWorkspacePublication(
      PrivateFileBinding(
        owner: db.localDataIdentity,
        objectId: 'pdf-source',
        revision: 1,
        logicalLength: bytes.length,
      ),
      Stream.value(bytes),
      expectation: expectation,
    );
    await candidate.publish();
    final adapter = DriftWorkspaceFileStore(
      db,
      storage,
      reader: WorkspaceTextReader(pdfBackend: pdf),
      legacyProjects: files.legacyProjects,
      privateReader: engine.bindWorkspaceReader(
        database: db,
        secureStorage: bootstrap,
      ),
    );
    return (
      adapter: adapter,
      ciphertext: File('${directory.path}/guest.pdf-source.1.ucpf'),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DocumentSnapshotFixture fixture;
  setUp(() async {
    fixture = DocumentSnapshotFixture();
    await fixture.open();
  });
  tearDown(() => fixture.close());

  test(
    'one captured PDF parse supplies2105 pure lines and coherent current metadata',
    () async {
      fixture.pdf.text = List.generate(2105, (i) => 'original $i').join('\n');
      await fixture.write('/home/source.pdf', utf8.encode('%PDF-original'));
      final selected = await fixture.files.readTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/source.pdf'),
      );
      await fixture.write('/home/source.pdf', utf8.encode('%PDF-new-head'));
      expect(selected.page(limit: 2000).text, startsWith('original 0\n'));
      expect(
        selected.page(offset: 2001, limit: 105).text,
        endsWith('original 2104'),
      );
      expect(
        () => selected.page(limit: 2105),
        throwsA(isA<WorkspaceException>()),
      );
      expect(selected.entry.revision, 1);
      expect(selected.headRevision, 1);
      expect(
        selected.entry.contentHash,
        sha256.convert(utf8.encode('%PDF-original')).toString(),
      );
      expect(fixture.pdf.calls, 1);
      expect(() => fixture.pdf.inputs.single[0] = 0, throwsUnsupportedError);
      expect(selected.derivation, WorkspaceTextDerivation.actualBytes);
    },
  );

  test(
    'explicit PDF history never attaches a rewritten head stored preview',
    () async {
      await fixture.write('/home/source.pdf', utf8.encode('%PDF-one'));
      await fixture.write('/home/source.pdf', utf8.encode('%PDF-two'));
      await fixture.preview('/home/source.pdf', 'new head authored preview');
      final selected = await fixture.files.readLegacyCompatibleTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/source.pdf'),
        historicalRevision: 1,
      );
      expect(utf8.decode(fixture.pdf.inputs.single), '%PDF-one');
      expect(selected.entry.revision, 1);
      expect(selected.headRevision, 2);
      expect(selected.storedPreview, isNull);
    },
  );

  test(
    'actual PPTX native worker joins exit and preserves80 slides beyond preview limit',
    () async {
      final source = await const AgentDocumentService().buildPptx(
        fileName: 'full',
        slides: [
          for (var i = 0; i < 80; i++)
            AgentDocumentSlideSpec(title: 'Slide$i', body: 'Body$i'),
        ],
      );
      var exits = 0;
      final reader = WorkspaceTextReader(
        documents: AgentDocumentService(onOfficeWorkerExited: () => exits++),
      );
      final store = DriftWorkspaceFileStore(
        fixture.db,
        fixture.storage,
        reader: reader,
        legacyProjects: fixture.files.legacyProjects,
      );
      await fixture.write('/home/full.pptx', source.bytes);
      final selected = await store.readTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/full.pptx'),
      );
      expect(selected.text, contains('Slide79'));
      expect(selected.text, contains('Body79'));
      expect(selected.derivation, WorkspaceTextDerivation.actualBytes);
      expect(exits, 1);
    },
  );

  for (final category in FixedPdfCategory.values) {
    test(
      'PDF ${category.name} has truthful categorical adapter meaning',
      () async {
        fixture.pdf.category = category;
        fixture.pdf.text = category == FixedPdfCategory.empty
            ? ''
            : 'original text';
        await fixture.write('/home/source.pdf', utf8.encode('%PDF-source'));
        final pending = fixture.files.readTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        );
        if (category == FixedPdfCategory.complete ||
            category == FixedPdfCategory.empty) {
          final selected = await pending;
          expect(selected.text, fixture.pdf.text);
          expect(selected.extractionAvailable, true);
          expect(selected.storedPreview, isNull);
        } else if (category == FixedPdfCategory.canceled) {
          await expectLater(
            pending,
            throwsA(isA<AgentRunCancelledException>()),
          );
        } else if (category == FixedPdfCategory.timeout) {
          await expectLater(pending, throwsA(isA<TimeoutException>()));
        } else {
          await expectLater(
            pending,
            throwsA(
              isA<WorkspaceException>().having(
                (e) => e.errorCode,
                'category',
                category == FixedPdfCategory.tooLarge
                    ? AppErrorCode.workspaceTooLarge
                    : AppErrorCode.workspaceBinaryFile,
              ),
            ),
          );
        }
        expect(fixture.pdf.calls, 1);
      },
    );
  }

  for (final mapped in [false, true]) {
    for (final hashed in [false, true]) {
      test(
        'legacy preview mapped=$mapped hashed=$hashed remains separate unproved data',
        () async {
          await fixture.legacy('owned.bin', mapped: mapped, hashed: hashed);
          final selected = await fixture.files.readLegacyCompatibleTextSnapshot(
            DocumentSnapshotFixture.scope,
            WorkspacePath.parse('/project/owned.bin'),
          );
          expect(selected.text, '');
          expect(selected.extractionAvailable, false);
          expect(
            selected.extractionFailureCode,
            AppErrorCode.workspaceBinaryFile,
          );
          expect(selected.storedPreview?.text, 'authored preview');
          expect(
            selected.storedPreview?.derivation,
            WorkspaceTextDerivation.legacyStoredPreview,
          );
          expect(
            selected.source,
            hashed
                ? WorkspaceSnapshotSource.physicalVerified
                : WorkspaceSnapshotSource.legacyObserved,
          );
          if (!hashed) {
            expect(
              selected.observedByteSha256,
              sha256.convert([65, 0, 66]).toString(),
            );
          }
        },
      );
    }
  }

  test(
    'private PDF authenticates before parsing and never hydrates forged plaintext cache',
    () async {
      final private = await fixture.privatePdf(utf8.encode('%PDF-private'));
      await fixture.preview('/home/private.pdf', 'x' * (26 * 1024 * 1024));
      final selected = await private.adapter.readLegacyCompatibleTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/private.pdf'),
      );
      expect(selected.source, WorkspaceSnapshotSource.privateAuthenticated);
      expect(selected.text, 'original text');
      expect(selected.storedPreview, isNull);
      expect(utf8.decode(fixture.pdf.inputs.single), '%PDF-private');
    },
  );

  test(
    'private ciphertext corruption cannot reach document parser or preview',
    () async {
      final private = await fixture.privatePdf(utf8.encode('%PDF-private'));
      final content = await private.ciphertext.readAsBytes();
      content[content.length - 1] ^= 1;
      await private.ciphertext.writeAsBytes(content, flush: true);
      await fixture.preview('/home/private.pdf', 'forged authored preview');
      await expectLater(
        private.adapter.readLegacyCompatibleTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/private.pdf'),
        ),
        throwsA(isA<PrivateFileException>()),
      );
      expect(fixture.pdf.calls, 0);
    },
  );

  test(
    'private DTO cannot relabel a stored preview as authenticated extraction',
    () {
      final entry = WorkspaceEntry(
        fileUuid: 'source',
        path: WorkspacePath.parse('/home/source.pdf'),
        kind: WorkspaceEntryKind.file,
        revision: 1,
        sizeBytes: 1,
        updatedAt: DateTime.utc(2026),
      );
      expect(
        () => WorkspaceTextRevision(
          entry: entry,
          headRevision: 1,
          source: WorkspaceSnapshotSource.privateAuthenticated,
          text: '',
          storedPreview: const WorkspaceStoredPreview('unproved'),
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'legacyObserved actual bytes preserve shipped malformedUTF8 replacement without cache',
    () async {
      await fixture.legacy(
        'owned.txt',
        mapped: false,
        hashed: false,
        preview: 'forged cache',
        bytes: [65, 0xff, 66],
      );
      final selected = await fixture.files.readLegacyCompatibleTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/project/owned.txt'),
      );
      expect(selected.text, 'A�B');
      expect(selected.derivation, WorkspaceTextDerivation.actualBytes);
      expect(selected.source, WorkspaceSnapshotSource.legacyObserved);
      expect(selected.storedPreview?.text, 'forged cache');
      expect(
        selected.observedByteSha256,
        sha256.convert([65, 0xff, 66]).toString(),
      );
    },
  );

  for (final extra in [0, 1]) {
    test(
      'fixed PDF adapter checks exact25MiB source boundary extra=$extra before parser',
      () async {
        final bytes = Uint8List(WorkspaceTextReader.maxSourceBytes + extra);
        final entry = WorkspaceEntry(
          fileUuid: 'source',
          path: WorkspacePath.parse('/home/source.pdf'),
          kind: WorkspaceEntryKind.file,
          revision: 1,
          sizeBytes: bytes.length,
          updatedAt: DateTime.utc(2026),
        );
        final reader = WorkspaceTextReader(pdfBackend: fixture.pdf);
        if (extra == 0) {
          final result = await reader.loadBytes(entry, bytes);
          expect(result.text, 'original text');
          expect(
            fixture.pdf.inputs.single.length,
            WorkspaceTextReader.maxSourceBytes,
          );
          expect(fixture.pdf.calls, 1);
        } else {
          await expectLater(
            reader.loadBytes(entry, bytes),
            throwsA(
              isA<WorkspaceException>().having(
                (e) => e.errorCode,
                'category',
                AppErrorCode.workspaceTooLarge,
              ),
            ),
          );
          expect(fixture.pdf.calls, 0);
        }
      },
    );
  }

  test(
    'physical actual-byte text and authored preview remain independent',
    () async {
      await fixture.write('/home/source.txt', utf8.encode('actual byte text'));
      await fixture.preview('/home/source.txt', 'different authored text');
      final selected = await fixture.files.readLegacyCompatibleTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/source.txt'),
      );
      expect(selected.text, 'actual byte text');
      expect(selected.storedPreview?.text, 'different authored text');
      expect(selected.derivation, WorkspaceTextDerivation.actualBytes);
      expect(selected.extractionAvailable, true);
    },
  );

  for (final extra in [0, 1]) {
    test(
      'legacy preview meters astralUTF16 after bounded SQL hydration extra=$extra',
      () async {
        await fixture.write('/home/source.pdf', utf8.encode('%PDF-source'));
        final preview =
            '${'😀' * (WorkspaceTextReader.maxSourceBytes ~/ 2)}${extra == 0 ? '' : 'x'}';
        await fixture.preview('/home/source.pdf', preview);
        final pending = fixture.files.readLegacyCompatibleTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        );
        if (extra == 0) {
          final selected = await pending;
          expect(
            selected.storedPreview?.text.length,
            WorkspaceTextReader.maxSourceBytes,
          );
          expect(selected.text, 'original text');
          expect(
            selected.storedPreview?.derivation,
            WorkspaceTextDerivation.legacyStoredPreview,
          );
        } else {
          await expectLater(
            pending,
            throwsA(
              isA<WorkspaceException>().having(
                (e) => e.errorCode,
                'category',
                AppErrorCode.workspaceTooLarge,
              ),
            ),
          );
          expect(fixture.pdf.calls, 0);
        }
      },
    );
  }

  test(
    'encoded preview bound refuses before hydration even when SQLite length stops atNUL',
    () async {
      await fixture.write('/home/source.pdf', utf8.encode('%PDF-source'));
      await fixture.db.customStatement(
        'UPDATE workspace_files SET extracted_text=CAST(zeroblob(?) AS TEXT)',
        [3 * WorkspaceTextReader.maxSourceBytes + 1],
      );
      await expectLater(
        fixture.files.readLegacyCompatibleTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'category',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
      expect(fixture.pdf.calls, 0);
    },
  );

  test(
    'foreign original database cannot admit a legacy stored preview',
    () async {
      await fixture.legacy('owned.bin', mapped: false, hashed: true);
      final selected = await fixture.files.readByteSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/project/owned.bin'),
      );
      final foreign = AppDatabase.forTesting(NativeDatabase.memory());
      try {
        await expectLater(
          fixture.repository.readWorkspaceStoredPreview(
            database: foreign,
            projectId: 1,
            snapshot: selected,
          ),
          throwsA(
            isA<WorkspaceException>().having(
              (e) => e.errorCode,
              'category',
              AppErrorCode.workspaceMountUnavailable,
            ),
          ),
        );
      } finally {
        await foreign.close();
      }
    },
  );

  test(
    'workspace independently refuses oversized parser text without partial success',
    () async {
      await fixture.write('/home/source.pdf', utf8.encode('%PDF-source'));
      fixture.pdf.text = 'x' * (WorkspaceTextReader.maxSourceBytes + 1);
      await expectLater(
        fixture.files.readLegacyCompatibleTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'category',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
      expect(fixture.pdf.calls, 1);
    },
  );

  for (final tag in [
    'private-file:v1:owned',
    'PRIVATE-FILE:v1:owned',
    ' private-file:v2:owned',
    'private-file:malformed',
  ]) {
    test('stored preview cannot bypass actual reserved locator $tag', () async {
      await fixture.legacy('owned.bin', mapped: false, hashed: true);
      final selected = await fixture.files.readByteSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/project/owned.bin'),
      );
      await fixture.db.customStatement(
        'UPDATE project_files SET file_path=?,extracted_text=?',
        [tag, 'private plaintext must not become a preview'],
      );
      await expectLater(
        fixture.repository.readWorkspaceStoredPreview(
          database: fixture.db,
          projectId: 1,
          snapshot: selected,
        ),
        throwsA(anyOf(isA<WorkspaceException>(), isA<PrivateFileException>())),
      );
    });
  }

  test(
    'default legacy snapshot ignores oversized preview while compatibility explicitly refuses it',
    () async {
      await fixture.legacy(
        'owned.txt',
        mapped: false,
        hashed: false,
        bytes: utf8.encode('actual source'),
      );
      await fixture.db.customStatement(
        'UPDATE project_files SET extracted_text=replace(hex(zeroblob(?)),\'00\',\'x\')',
        [WorkspaceTextReader.maxSourceBytes + 1],
      );
      final path = WorkspacePath.parse('/project/owned.txt');
      final selected = await fixture.files.readTextSnapshot(
        DocumentSnapshotFixture.scope,
        path,
      );
      expect(selected.text, 'actual source');
      expect(selected.storedPreview, isNull);
      await expectLater(
        fixture.files.readLegacyCompatibleTextSnapshot(
          DocumentSnapshotFixture.scope,
          path,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'category',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
    },
  );

  test(
    'default legacy invalidUTF8 refuses while explicit compatibility observes replacement',
    () async {
      await fixture.legacy(
        'owned.txt',
        mapped: false,
        hashed: false,
        bytes: [65, 0xff, 66],
      );
      final path = WorkspacePath.parse('/project/owned.txt');
      await expectLater(
        fixture.files.readTextSnapshot(DocumentSnapshotFixture.scope, path),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'category',
            AppErrorCode.workspaceBinaryFile,
          ),
        ),
      );
      final selected = await fixture.files.readLegacyCompatibleTextSnapshot(
        DocumentSnapshotFixture.scope,
        path,
      );
      expect(selected.text, 'A�B');
      expect(selected.source, WorkspaceSnapshotSource.legacyObserved);
      expect(selected.derivation, WorkspaceTextDerivation.actualBytes);
    },
  );
}
