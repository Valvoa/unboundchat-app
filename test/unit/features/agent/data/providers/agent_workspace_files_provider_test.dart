// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart' hide AttachmentType;
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_workspace_files_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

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

class _Picker extends FilePickerPlatform {
  _Picker(this.files);
  final List<PlatformFile> files;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async => FilePickerResult(files);
}

class _FakeFilePickerService extends FilePickerService {
  _FakeFilePickerService(this.attachments, {this.rejectedCount = 0});

  final List<PickedAttachment> attachments;
  final int rejectedCount;

  @override
  Future<List<PickedAttachment>> pickAnyFiles({
    bool forWorkspace = false,
    bool allowMultiple = true,
    List<String>? rejectedFiles,
    List<AttachmentRejection>? rejections,
  }) async {
    rejectedFiles?.addAll(
      List<String>.generate(rejectedCount, (index) => 'rejected-$index'),
    );
    return attachments;
  }
}

late AppDatabase _db;

void main() {
  late Directory tempRoot;
  late AgentRunRepository runRepository;
  ProviderContainer? container;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_workspace_provider_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    _db = createTestDatabase();
    runRepository = AgentRunRepository(_db);
  });

  tearDown(() async {
    container?.dispose();
    AppDirectories.clearCache();
    await _db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test('classifies picked files using MIME type and extension', () {
    container = _container(_FakeFilePickerService(const []));
    final controller = container!.read(agentWorkspaceFilesControllerProvider);

    expect(
      controller.classifyAttachment(
        _attachment(path: 'image.png', mimeType: 'image/png'),
      ),
      AgentWorkspaceFileKind.image,
    );
    expect(
      controller.classifyAttachment(
        _attachment(path: 'data.json', mimeType: 'application/json'),
      ),
      AgentWorkspaceFileKind.data,
    );
    expect(
      controller.classifyAttachment(
        _attachment(
          path: 'query.graphql',
          mimeType: 'application/octet-stream',
        ),
      ),
      AgentWorkspaceFileKind.data,
    );
    expect(
      controller.classifyAttachment(
        _attachment(path: 'notes.md', mimeType: 'text/markdown'),
      ),
      AgentWorkspaceFileKind.document,
    );
  });

  test('Add files preserves workspace picture names and bytes', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final image = img.Image(width: 3, height: 2)
      ..setPixelRgb(1, 1, 25, 120, 240);
    final originals = {
      'logo.bmp': img.encodeBmp(image),
      'reference.png': img.encodeJpg(image),
    };
    final files = <PlatformFile>[];
    for (final entry in originals.entries) {
      final file = await File(
        p.join(tempRoot.path, entry.key),
      ).writeAsBytes(entry.value);
      files.add(
        PlatformFile(
          path: file.path,
          name: entry.key,
          size: entry.value.length,
        ),
      );
    }
    final previous = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = previous);
    FilePickerPlatform.instance = _Picker(files);
    container = _container(FilePickerService());
    final result = await container!
        .read(agentWorkspaceFilesControllerProvider)
        .pickAndAddFiles(run: run);
    expect(result.addedCount, 2);
    expect(result.rejectedCount, 0);
    final repository = AgentWorkspaceRepository(_db);
    final stored = await repository.getFiles(run.id);
    expect(
      stored.map((file) => file.fileName),
      unorderedEquals(originals.keys),
    );
    for (final file in stored) {
      expect(
        await repository.readStoredFileBytes(runId: run.id, fileId: file.id),
        originals[file.fileName],
      );
    }
  });

  test(
    'picker add updates provider stream and soft delete removes row',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      final source = File(p.join(tempRoot.path, 'notes.txt'));
      await source.writeAsString('streamed notes');
      container = _container(
        _FakeFilePickerService([
          _attachment(path: source.path, mimeType: 'text/plain'),
        ], rejectedCount: 1),
      );
      final values = <AsyncValue<List<AgentWorkspaceFileEntry>>>[];
      final subscription = container!.listen(
        agentWorkspaceFileEntriesProvider(run.id),
        (_, next) => values.add(next),
        fireImmediately: true,
      );

      await _waitFor(
        () => values.any((value) => _entries(value)?.isEmpty ?? false),
      );
      final result = await container!
          .read(agentWorkspaceFilesControllerProvider)
          .pickAndAddFiles(run: run);

      expect(result.addedCount, 1);
      expect(result.rejectedCount, 1);
      await _waitFor(() => values.any((value) => _entries(value)?.length == 1));
      final entry = _entries(values.last)!.single;
      expect(entry.fileName, 'notes.txt');
      expect(entry.extractionStatus, AgentWorkspaceExtractionStatus.extracted);
      expect(entry.hasPreview, isTrue);

      final removed = await container!
          .read(agentWorkspaceFilesControllerProvider)
          .softDelete(runId: run.id, fileId: entry.id);

      expect(removed, isTrue);
      await _waitFor(
        () => values.isNotEmpty && (_entries(values.last)?.isEmpty ?? false),
      );
      subscription.close();
    },
  );

  test('preview truncates extracted text and redacts host paths', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final source = File(p.join(tempRoot.path, 'notes.txt'));
    await source.writeAsString(
      'Alpha ${r'C:\Users\example\secret.txt'} ${'x' * 80}',
    );
    container = _container(
      _FakeFilePickerService([
        _attachment(path: source.path, mimeType: 'text/plain'),
      ]),
    );
    final controller = container!.read(agentWorkspaceFilesControllerProvider);
    await controller.pickAndAddFiles(run: run);
    final file = (await AgentWorkspaceRepository(_db).getFiles(run.id)).single;

    final preview = await controller.preview(
      runId: run.id,
      fileId: file.id,
      maxChars: 24,
    );

    expect(preview, isNotNull);
    expect(preview!.isTruncated, isTrue);
    expect(preview.text, hasLength(24));
    expect(preview.text, contains('[local path]'));
    expect(preview.text, isNot(contains(r'C:\Users')));
  });

  test('provider maps failure extraction status from metadata', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    await _db
        .into(_db.agentWorkspaceFiles)
        .insert(
          AgentWorkspaceFilesCompanion.insert(
            runId: run.id,
            filePath: 'workspace/broken.docx',
            fileName: 'broken.docx',
            kind: AgentWorkspaceFileKind.document,
            fileSize: 10,
            metadata: Value(
              jsonEncode({agentWorkspaceExtractionStatusMetadataKey: 'failed'}),
            ),
          ),
        );
    container = _container(_FakeFilePickerService(const []));

    final values = <AsyncValue<List<AgentWorkspaceFileEntry>>>[];
    final subscription = container!.listen(
      agentWorkspaceFileEntriesProvider(run.id),
      (_, next) => values.add(next),
      fireImmediately: true,
    );
    await _waitFor(() => values.any((value) => _entries(value)?.length == 1));
    final entries = _entries(values.last)!;
    subscription.close();

    expect(entries, hasLength(1));
    expect(entries.single.fileName, 'broken.docx');
    expect(
      entries.single.extractionStatus,
      AgentWorkspaceExtractionStatus.failed,
    );
    expect(entries.single.hasPreview, isFalse);
  });
}

ProviderContainer _container(FilePickerService filePickerService) {
  return ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(_db),
      filePickerServiceProvider.overrideWithValue(filePickerService),
    ],
  );
}

PickedAttachment _attachment({required String path, required String mimeType}) {
  final name = p.basename(path);
  final file = File(path);
  return PickedAttachment(
    path: path,
    name: name,
    size: file.existsSync() ? file.lengthSync() : 128,
    mimeType: mimeType,
    type: mimeType.startsWith('image/')
        ? AttachmentType.image
        : AttachmentType.document,
  );
}

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 40; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  throw TimeoutException('Timed out waiting for provider update');
}

List<AgentWorkspaceFileEntry>? _entries(
  AsyncValue<List<AgentWorkspaceFileEntry>> value,
) {
  return value.when(
    data: (entries) => entries,
    error: (_, _) => null,
    loading: () => null,
  );
}
