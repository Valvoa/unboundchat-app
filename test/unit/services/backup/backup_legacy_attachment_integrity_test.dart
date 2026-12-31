// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_set_aside.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/backup/cloud_providers/cloud_provider.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/shared/providers/pending_backup_restore.dart';

import '../../../helpers/backup_restore_fixture.dart';
import '../../../helpers/joined_test_body.dart';
import '../../../helpers/mock_cloud_provider.dart';
import '../../../helpers/test_data_builders.dart';

typedef _AttachmentInput = ({
  String relativePath,
  String name,
  List<int>? bytes,
});

const unique = (
  relativePath: 'unique.bin',
  name: 'unique.bin',
  bytes: [11, 12, 13],
);
const backslash = (
  relativePath: r'label\photo.bin',
  name: r'label\photo.bin',
  bytes: [21, 22, 23],
);
const sharedA = (
  relativePath: 'left/shared.bin',
  name: 'shared.bin',
  bytes: [31, 32, 33],
);
const sharedB = (
  relativePath: 'right/shared.bin',
  name: 'shared.bin',
  bytes: [41, 42, 43],
);
const absent = (relativePath: 'absent.bin', name: 'absent.bin', bytes: null);

Future<({File file, List<int> attachmentIds})> _writeArchive(
  BackupRestoreFixture fixture,
  Directory source,
  List<_AttachmentInput> inputs, {
  required int version,
  required bool normalizeZipName,
}) async {
  await fixture.destination(source, const LocalDataIdentity.guest());
  final database = fixture.database;
  final conversation = await insertTestConversation(database, title: 'source');
  final ids = <int>[];
  final sourceFiles = <String, File>{};
  final inventory = <String, Uint8List>{};
  for (final (index, input) in inputs.indexed) {
    final message = await insertTestMessage(
      database,
      conversationId: conversation.id,
      content: 'synthetic attachment $index',
    );
    final storedPath = p.posix.join('/synthetic-source', input.relativePath);
    final file = File(p.join(source.path, 'attachment-$index'));
    final id = await database
        .into(database.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: storedPath,
            fileName: input.name,
            type: AttachmentType.document,
            fileSize: input.bytes?.length ?? 3,
          ),
        );
    ids.add(id);
    if (input.bytes case final bytes?) {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
      sourceFiles[storedPath] = file;
    }
  }
  // Same database traversal and POSIX host basename map as the old writer.
  final sourceRows = await database.select(database.attachments).get();
  expect(sourceRows.map((row) => row.id), ids);
  for (final row in sourceRows) {
    final file = sourceFiles[row.filePath];
    if (file != null) {
      final key = version == 1
          ? p.posix.basename(row.filePath)
          : 'by-id-${row.id}';
      inventory[key] = await file.readAsBytes();
    }
  }

  final snapshot = File(p.join(fixture.root.path, 'snapshot.sqlite'));
  await database.createConsistentSnapshot(snapshot);
  final databaseBytes = await snapshot.readAsBytes();
  final checksumService = BackupFileService();
  final checksums = {
    'database': await checksumService.calculateChecksum(databaseBytes),
    for (final entry in inventory.entries)
      'attachments/${entry.key}': await checksumService.calculateChecksum(
        entry.value,
      ),
  };
  final manifest = BackupManifest(
    version: version,
    appVersion: '1.0.0',
    createdAt: DateTime.utc(2025),
    platform: 'linux',
    schemaVersion: version == 1 ? 7 : 8,
    statistics: BackupStatistics(
      foldersCount: 0,
      systemPromptsCount: 0,
      conversationsCount: 1,
      messagesCount: inputs.length,
      attachmentsCount: inventory.length,
      attachmentsSizeBytes: inventory.values.fold(
        0,
        (total, bytes) => total + bytes.length,
      ),
      databaseSizeBytes: databaseBytes.length,
    ),
    checksums: checksums,
  ).toJson();
  if (version == 1) manifest.remove('settings_included');
  final archive = Archive();
  void addFile(String name, List<int> bytes) {
    archive.addFile(ArchiveFile.noCompress(name, bytes.length, bytes));
  }

  addFile('manifest.json', utf8.encode(jsonEncode(manifest)));
  addFile('database.sqlite', databaseBytes);
  addFile('api_keys.json.enc', []);
  addFile('preferences.json', utf8.encode('{"analytics_enabled":true}'));
  final zipNames = <String>[];
  for (final entry in inventory.entries) {
    final key = normalizeZipName ? entry.key.replaceAll(r'\', '/') : entry.key;
    final wireName = 'attachments/$key';
    zipNames.add(wireName);
    addFile(wireName, entry.value);
  }
  final zip = Uint8List.fromList(ZipEncoder().encode(archive));
  final decoded = ZipDecoder().decodeBytes(zip);
  expect(
    decoded.files
        .where((file) => file.name.startsWith('attachments/'))
        .map((file) => file.name),
    zipNames,
  );
  final backup = File(p.join(fixture.root.path, 'synthetic.unboundbackup'));
  final wrapped = BackupEncryptionService().createUnencryptedBackup(
    archiveData: zip,
  );
  await backup.writeAsBytes(wrapped);
  expect(
    BackupFileHeader.fromBytes(wrapped)?.fileVersion,
    BackupFileHeader.versionUnencrypted,
  );
  await snapshot.delete();
  return (file: backup, attachmentIds: ids);
}

typedef _Decide =
    Future<bool?> Function(
      RestorePartialPreview,
      RestoreCancellationToken,
      File,
      ProviderContainer,
    );

Future<Future<void> Function()> _holdLiveMedia(
  BackupRestoreFixture fixture,
) async {
  final identity = fixture.database.localDataIdentity;
  final entered = Completer<void>();
  final release = Completer<void>();
  Never unused() => throw StateError('Unexpected media write');
  final vault = HermesMediaVault(
    identity: identity,
    admission: fixture.container.read(localDataWorkAdmissionBarrierProvider)
      ..open(identity),
    exports: fixture.container.read(localDataExportOperationBarrierProvider),
    isCurrent: () => true,
    storage: HermesMediaStorageDriver(
      read: (_) async {
        entered.complete();
        await release.future;
        return null;
      },
      list: unused,
      stage: (_) => unused(),
      publish: (_) => unused(),
      invalidate: (_, _) => unused(),
      claimDelete: (_) => unused(),
      finishDelete: (_) => unused(),
      replaceReceipt: (_) => unused(),
    ),
  );
  final read = expectLater(
    vault.readVerifiedBytes(
      const HermesMediaAssetVersion('11111111-1111-4111-8111-111111111111', 1),
    ),
    throwsA(isA<HermesMediaUnavailableException>()),
  );
  await entered.future;
  return () async {
    release.complete();
    await read;
    await vault.quiesce();
  };
}

Future<void> _restoreArchive(
  BackupRestoreFixture fixture,
  List<_AttachmentInput> inputs, {
  required int version,
  required bool normalizeZipName,
  required BackupErrorType? expectedError,
  _Decide? decide,
  List<int>? expectedRestoredIndexes,
  bool signedIn = false,
  bool cloud = false,
  bool changesInput = false,
  int? expectedManifestAttachmentCount,
  DateTime? resetAt,
  Completer<bool?>? lateApproval,
}) async {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  try {
    final source = Directory(p.join(fixture.root.path, 'source'));
    final backup = await _writeArchive(
      fixture,
      source,
      inputs,
      version: version,
      normalizeZipName: normalizeZipName,
    );
    fixture.secureValues.clear();
    SharedPreferences.setMockInitialValues({});
    final identity = signedIn
        ? LocalDataIdentity.authenticated('synthetic-restore-destination')
        : const LocalDataIdentity.guest();
    await fixture.destination(
      Directory(p.join(fixture.root.path, 'destination')),
      identity,
      useProductionHooks: true,
    );
    final files = BackupFileService(identity: identity);
    File? protected;
    if (resetAt != null) {
      final db = await AppDatabase.getDatabaseFile(identity: identity);
      await db.writeAsString('lost');
      await LocalDataSetAside(clock: () => resetAt).run(
        database: db,
        identity: identity,
        appVersion: 'test',
        reason: 'missing_key',
      );
      protected = await files.saveBackupFile(Uint8List(1), 'old.unboundbackup');
      await protected.setLastModified(DateTime.utc(2023));
    }
    final sentinel = await insertTestConversation(
      fixture.container.read(databaseProvider),
      title: 'destination sentinel',
    );
    await insertTestMessage(
      fixture.database,
      conversationId: sentinel.id,
      content: 'destination sentinel message',
    );
    await source.delete(recursive: true);

    final progress = <BackupProgress>[];
    final cancellationToken = RestoreCancellationToken();
    final initially = await backup.file.readAsBytes();
    var decisions = 0;
    final RestorePartialConfirmation? confirm = decide == null
        ? null
        : (preview) async {
            decisions++;
            final retained = await fixture.database
                .select(fixture.database.conversations)
                .getSingle();
            expect(retained.title, 'destination sentinel');
            return decide(
              preview,
              cancellationToken,
              backup.file,
              fixture.container,
            );
          };
    final releaseMedia = signedIn ? await _holdLiveMedia(fixture) : null;
    try {
      final result = cloud
          ? await fixture.backup.restoreFromCloud(
              fileId: 'offline-fixture',
              provider: _offlineCloud(backup.file),
              onProgress: progress.add,
              cancellationToken: cancellationToken,
              confirmPartialRestore: confirm,
            )
          : await fixture.container
                .read(settingsBackupControllerProvider)
                .restoreFromFile(
                  filePath: backup.file.path,
                  onProgress: progress.add,
                  cancellationToken: cancellationToken,
                  confirmPartialRestore: confirm,
                );
      if (protected != null) {
        await files.cleanupOldBackups(0);
        expect(await protected.exists(), isTrue);
      }
      lateApproval?.complete(true);
      if (changesInput) {
        expect(await backup.file.readAsBytes(), isNot(initially));
      } else {
        expect(await backup.file.readAsBytes(), initially);
      }
      expect(
        decisions,
        decide == null ||
                version == 5 ||
                inputs.every((input) => input == unique)
            ? 0
            : 1,
      );
      await _expectRestore(
        fixture,
        inputs,
        backup.attachmentIds,
        result,
        expectedError,
        progress,
        cancellationToken,
        lines,
        identity: identity,
        expectedRestoredIndexes: expectedRestoredIndexes,
        expectedManifestAttachmentCount: expectedManifestAttachmentCount,
      );
    } finally {
      await releaseMedia?.call();
    }
  } finally {
    AppLogger.instance.clearSessionSink();
  }
}

CloudProvider _offlineCloud(File source) {
  final provider = MockCloudProvider();
  when(
    () => provider.downloadBackupStream(
      fileId: 'offline-fixture',
      onProgress: any(named: 'onProgress'),
    ),
  ).thenAnswer((_) async => source.openRead());
  return provider;
}

Future<void> _expectRestore(
  BackupRestoreFixture fixture,
  List<_AttachmentInput> inputs,
  List<int> ids,
  RestoreResult result,
  BackupErrorType? expectedError,
  List<BackupProgress> progress,
  RestoreCancellationToken cancellationToken,
  List<String> lines, {
  required LocalDataIdentity identity,
  required List<int>? expectedRestoredIndexes,
  required int? expectedManifestAttachmentCount,
}) async {
  // Reopen a native database connection to read the installed on-disk state.
  final installed = AppDatabase(identity: identity);
  try {
    final rows = await installed.select(installed.attachments).get();
    rows.sort((a, b) => a.id.compareTo(b.id));
    final restoredBytes = [
      for (final row in rows) await File(row.filePath).readAsBytes(),
    ];
    final conversations = await installed.select(installed.conversations).get();
    final messages = await installed.select(installed.messages).get();
    messages.sort((a, b) => a.id.compareTo(b.id));
    final restoredIds = rows.map((row) => row.id).toList();
    final started = lines.singleWhere(
      (line) => line.contains('event=backup.restore.progress phase=started'),
    );
    final operationId = RegExp(
      r'operationId=(\d+)',
    ).firstMatch(started)!.group(1);
    final failures = lines.where(
      (line) =>
          line.contains('event=backup.restore.failed ') ||
          line.contains('event=backup.restore.cancelled '),
    );
    final selected =
        expectedRestoredIndexes ?? List.generate(inputs.length, (i) => i);
    final successes = lines.where(
      (line) => line.contains('event=backup.restore.ok '),
    );

    expect(
      {
        'success': result.success,
        'type': result.errorType,
        'reportedAttachments': result.restoredStats?.attachmentsCount,
        'attachmentIds': restoredIds,
        'bytes': restoredBytes,
        'conversationTitles': conversations.map((row) => row.title).toList(),
        'messageContents': messages.map((row) => row.content).toList(),
      },
      {
        'success': expectedError == null,
        'type': expectedError,
        'reportedAttachments': expectedError == null
            ? expectedManifestAttachmentCount ?? selected.length
            : null,
        'attachmentIds': expectedError == null
            ? [for (final i in selected) ids[i]]
            : <int>[],
        'bytes': expectedError == null
            ? [for (final i in selected) inputs[i].bytes!]
            : <List<int>>[],
        'conversationTitles': [
          expectedError == null ? 'source' : 'destination sentinel',
        ],
        'messageContents': expectedError == null
            ? [
                for (final index in Iterable<int>.generate(inputs.length))
                  'synthetic attachment $index',
              ]
            : ['destination sentinel message'],
      },
    );
    if (expectedError case final error?) {
      expect(progress.last.stage, BackupStage.failed);
      expect(cancellationToken.isCancellable, isTrue);
      expect(progress.every((item) => item.cancellable), isTrue);
      expect(
        progress.map((item) => item.stage),
        isNot(contains(BackupStage.restoringDatabase)),
      );
      verifyNever(fixture.sync.beginLocalDataPartitionSwitch);
      expect(successes, isEmpty);
      final failure = failures.single;
      expect(
        failure,
        contains(
          error == BackupErrorType.cancelled
              ? 'event=backup.restore.cancelled '
              : 'event=backup.restore.failed ',
        ),
      );
      expect(result.isPartial, isFalse);
      expect(
        lines.where(
          (line) => line.contains('event=backup.restore_cleanup.degraded '),
        ),
        isEmpty,
      );
      expect(failure, contains('operationId=$operationId '));
      expect(failure, contains('errorCode=${error.errorCode}'));
      expect(failure, contains('elapsedMs='));
      for (final input in inputs) {
        expect(failure, isNot(contains(input.name)));
      }
      expect(failure, isNot(contains(fixture.root.path)));
    } else {
      expect(failures, isEmpty);
      final success = successes.single;
      expect(success, contains('operationId=$operationId '));
      expect(rows.map((row) => row.messageId), [
        for (final i in selected) messages[i].id,
      ]);
      expect(rows.map((row) => row.filePath).toSet(), hasLength(rows.length));
      expect(result.isPartial, expectedRestoredIndexes != null);
      if (result.partialSummary case final summary?) {
        final collisionCount = inputs.contains(sharedA) ? 2 : 0;
        expect(summary.restoredAttachmentCount, selected.length);
        expect(summary.omittedSharedBasenameCount, collisionCount);
        expect(summary.omittedMissingPayloadCount, 1);
        expect(success, contains('restoredAttachmentCount=${selected.length}'));
        expect(success, contains('omittedSharedBasenameCount=$collisionCount'));
        expect(success, contains('omittedMissingPayloadCount=1'));
        final decision = lines.singleWhere(
          (line) => line.contains('phase=partial_confirmation'),
        );
        expect(decision, contains('operationId=$operationId '));
        for (final line in [decision, success]) {
          expect(line, isNot(contains('shared.bin')));
          expect(line, isNot(contains('absent.bin')));
          expect(line, isNot(contains('synthetic-source')));
        }
      }
    }
  } finally {
    await installed.close();
  }
}

Future<void> _expectCommittedPartialWithCleanupFailure(
  BackupRestoreFixture fixture,
) async {
  final source = Directory(p.join(fixture.root.path, 'source'));
  final backup = await _writeArchive(
    fixture,
    source,
    [sharedA, unique, sharedB, absent],
    version: 1,
    normalizeZipName: false,
  );
  fixture.secureValues.clear();
  const identity = LocalDataIdentity.guest();
  await fixture.destination(
    Directory(p.join(fixture.root.path, 'destination')),
    identity,
    useProductionHooks: true,
  );
  await insertTestConversation(
    fixture.container.read(databaseProvider),
    title: 'destination sentinel',
  );
  await source.delete(recursive: true);

  Directory? failedDirectory;
  final service = fixture.container.read(
    Provider(
      (ref) => BackupService(
        ref,
        temporaryDirectoryDeleter: (directory) async {
          if (p.basename(directory.path).startsWith('install-')) {
            failedDirectory = directory;
            throw const FileSystemException('injected install cleanup failure');
          }
          await directory.delete(recursive: true);
        },
      ),
    ),
  );
  final lines = <String>[];
  final progress = <BackupProgress>[];
  AppLogger.instance.installSessionSink(lines.add);
  try {
    final handoff = fixture.container.read(
      pendingBackupRestoreProvider.notifier,
    );
    final result = await handoff.run(
      () => service.restoreFromFile(
        filePath: backup.file.path,
        confirmPartialRestore: (_) async => true,
        onProgress: progress.add,
      ),
    );
    final pending = fixture.container
        .read(pendingBackupRestoreProvider)!
        .result!;

    // Check the real fault, durable journal and on-disk subset before checking
    // the return value that used to hide the committed outcome.
    expect(failedDirectory, isNotNull);
    expect(
      await File(p.join(failedDirectory!.path, 'database.sqlite')).exists(),
      isTrue,
    );
    final cleanup = lines.singleWhere(
      (line) => line.contains(
        'event=backup.restore_cleanup.degraded phase=restore_temporary_file ',
      ),
    );
    expect(cleanup, contains('errorCode=backup_file_access_denied'));
    final journal = await fixture.container
        .read(secureStorageProvider)
        .readPendingBackupRestoreTransaction();
    expect(jsonDecode(journal!), containsPair('phase', 'committed'));
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getBool('analytics_enabled'), isTrue);
    expect(preferences.containsKey('analytics_enabled_unconfirmed'), isFalse);
    // The running app keeps using its database while the journal remains.
    final installed = fixture.container.read(databaseProvider);
    final rows = await installed.select(installed.attachments).get();
    expect(rows.single.id, backup.attachmentIds[1]);
    expect(await File(rows.single.filePath).readAsBytes(), unique.bytes);
    final conversations = await installed.select(installed.conversations).get();
    expect(conversations.single.title, 'source');
    final messages = await installed.select(installed.messages).get();
    expect(messages, hasLength(4));

    final started = lines.singleWhere(
      (line) => line.contains('event=backup.restore.progress phase=started'),
    );
    final operationId = RegExp(
      r'operationId=(\d+)',
    ).firstMatch(started)!.group(1);
    final terminals = lines.where(
      (line) =>
          line.contains('event=backup.restore.ok ') ||
          line.contains('event=backup.restore.failed '),
    );
    final terminal = terminals.first;
    expect(terminal, contains('operationId=$operationId '));
    expect(terminal, contains('errorCode=backup_post_install_failure'));
    expect(terminal, contains('elapsedMs='));

    List<int?> counts(RestorePartialSummary? summary) => [
      summary?.restoredAttachmentCount,
      summary?.omittedSharedBasenameCount,
      summary?.omittedMissingPayloadCount,
    ];
    int? terminalCount(String key) {
      final value = RegExp(
        ' $key=([0-9]+)(?: |\$)',
      ).firstMatch(terminal)?.group(1);
      return value == null ? null : int.parse(value);
    }

    expect(
      {
        'committed partial result': result.success,
        'cleanup classification': result.errorType,
        'attachment inventory': result.restoredStats?.attachmentsCount,
        'attachment inventory bytes':
            result.restoredStats?.attachmentsSizeBytes,
        'result counts': counts(result.partialSummary),
        'handoff success': pending.success,
        'handoff cleanup classification': pending.errorType,
        'handoff counts': counts(pending.partialSummary),
        'terminal count': terminals.length,
        'terminal success': terminal.contains('event=backup.restore.ok '),
        'terminal counts': [
          terminalCount('restoredAttachmentCount'),
          terminalCount('omittedSharedBasenameCount'),
          terminalCount('omittedMissingPayloadCount'),
        ],
        'last progress stage': progress.last.stage,
      },
      {
        'committed partial result': true,
        'cleanup classification': BackupErrorType.databaseError,
        'attachment inventory': 1,
        'attachment inventory bytes': 3,
        'result counts': [1, 2, 1],
        'handoff success': true,
        'handoff cleanup classification': BackupErrorType.databaseError,
        'handoff counts': [1, 2, 1],
        'terminal count': 1,
        'terminal success': true,
        'terminal counts': [1, 2, 1],
        'last progress stage': BackupStage.complete,
      },
      reason:
          'post-install cleanup must preserve the committed partial outcome',
    );
  } finally {
    AppLogger.instance.clearSessionSink();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'reports the committed partial restore when install cleanup fails',
    () async {
      final owner = JoinedTestBody();
      final fixture = BackupRestoreFixture();
      await fixture.initialize();
      addTearDown(() async {
        await owner.join();
        await fixture.close();
      });
      return owner.run(
        () => _expectCommittedPartialWithCleanupFailure(fixture),
      );
    },
  );

  final lateApproval = Completer<bool?>();

  void restoreTest(
    String description,
    List<_AttachmentInput> inputs, {
    int version = 1,
    bool normalizeZipName = false,
    BackupErrorType? expectedError,
    _Decide? decide,
    List<int>? expectedRestoredIndexes,
    bool signedIn = false,
    bool cloud = false,
    bool changesInput = false,
    int? expectedManifestAttachmentCount,
    DateTime? resetAt,
    bool holdApproval = false,
  }) {
    test(description, () async {
      final owner = JoinedTestBody();
      final fixture = BackupRestoreFixture();
      await fixture.initialize();
      addTearDown(() async {
        await owner.join();
        await fixture.close();
      });
      return owner.run(
        () => _restoreArchive(
          fixture,
          inputs,
          version: version,
          normalizeZipName: normalizeZipName,
          expectedError: expectedError,
          decide: decide,
          expectedRestoredIndexes: expectedRestoredIndexes,
          signedIn: signedIn,
          cloud: cloud,
          changesInput: changesInput,
          expectedManifestAttachmentCount: expectedManifestAttachmentCount,
          resetAt: resetAt,
          lateApproval: holdApproval ? lateApproval : null,
        ),
      );
    });
  }

  Future<bool?> unexpectedDecision(
    RestorePartialPreview _,
    RestoreCancellationToken _,
    File _,
    ProviderContainer _,
  ) async => fail('A complete restore requires no decision');

  // The fixture manifest is dated January 2025.
  for (final year in [2024, 2026]) {
    for (final partial in [true, false]) {
      restoreTest(
        'A 2025 restore (partial=$partial) keeps copies protected since $year',
        [unique, if (partial) absent],
        resetAt: DateTime.utc(year),
        expectedRestoredIndexes: partial ? [0] : null,
        decide: partial ? (_, _, _, _) async => true : unexpectedDecision,
      );
    }
  }
  restoreTest('restores a v1 attachment with a unique basename', [
    unique,
  ], decide: unexpectedDecision);
  restoreTest(
    'restores repeated v1 references to one source path with separate row copies',
    [unique, unique],
    expectedManifestAttachmentCount: 1,
    decide: unexpectedDecision,
  );
  restoreTest(
    'refuses a v1 archive with a literal backslash in the ZIP name',
    [backslash],
    expectedError: BackupErrorType.corruptedBackup,
  );
  restoreTest(
    'refuses a v1 archive with a slash-normalized ZIP name and a backslash checksum key',
    [backslash],
    normalizeZipName: true,
    expectedError: BackupErrorType.corruptedBackup,
  );
  restoreTest(
    'refuses a v1 basename shared by distinct attachment files',
    [sharedA, sharedB],
    expectedError: BackupErrorType.corruptedBackup,
  );
  restoreTest(
    'refuses a v1 archive missing a referenced attachment payload',
    [unique, absent],
    expectedError: BackupErrorType.corruptedBackup,
  );
  restoreTest(
    'refuses a v1 archive with rows and no attachment evidence',
    [absent],
    expectedError: BackupErrorType.corruptedBackup,
  );
  restoreTest(
    'accepts proven v1 bytes and names every omitted row',
    [sharedA, unique, sharedB, absent],
    expectedRestoredIndexes: [1],
    decide: (preview, _, _, container) async {
      await container
          .read(localDataExportOperationBarrierProvider)
          .waitForIdle();
      expect(preview.summary.restoredAttachmentCount, 1);
      expect(preview.summary.omittedSharedBasenameCount, 2);
      expect(preview.summary.omittedMissingPayloadCount, 1);
      expect(
        [
          for (final row in preview.omissions)
            (row.attachmentId, row.fileName, row.conversationTitle, row.reason),
        ],
        [
          (
            1,
            'shared.bin',
            'source',
            RestoreAttachmentOmissionReason.sharedBasename,
          ),
          (
            3,
            'shared.bin',
            'source',
            RestoreAttachmentOmissionReason.sharedBasename,
          ),
          (
            4,
            'absent.bin',
            'source',
            RestoreAttachmentOmissionReason.missingPayload,
          ),
        ],
      );
      return true;
    },
  );
  restoreTest(
    'accepts a downloaded v1 archive with zero payloads and references',
    [absent],
    cloud: true,
    expectedRestoredIndexes: [],
    decide: (preview, _, _, _) async {
      expect(
        preview.omissions.single.reason,
        RestoreAttachmentOmissionReason.missingPayload,
      );
      expect(preview.summary.restoredAttachmentCount, 0);
      return true;
    },
  );
  restoreTest(
    'signed-in v1 refusal preserves the reported error during live media I/O',
    [sharedA, sharedB],
    signedIn: true,
    expectedError: BackupErrorType.corruptedBackup,
  );
  restoreTest(
    'signed-in v1 cancellation wins over late approval during live media I/O',
    [unique, absent],
    signedIn: true,
    expectedError: BackupErrorType.cancelled,
    holdApproval: true,
    decide: (_, cancellation, _, _) {
      cancellation.cancel();
      return lateApproval.future;
    },
  );
  restoreTest(
    'declining a v1 partial restore preserves the destination',
    [unique, absent],
    expectedError: BackupErrorType.cancelled,
    decide: (_, _, _, _) async => false,
  );
  restoreTest(
    'a v1 decision unavailable after disposal preserves the destination',
    [unique, absent],
    expectedError: BackupErrorType.cancelled,
    decide: (_, _, _, _) async => null,
  );
  restoreTest(
    'changing the active identity retires a pending v1 decision',
    [unique, absent],
    expectedError: BackupErrorType.cancelled,
    decide: (_, _, _, container) async {
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(
            LocalDataIdentity.authenticated('synthetic-next-destination'),
          );
      return true;
    },
  );
  restoreTest(
    'changing the local archive during the v1 decision invalidates approval',
    [unique, absent],
    changesInput: true,
    expectedError: BackupErrorType.corruptedBackup,
    decide: (_, _, archive, _) async {
      final bytes = await archive.readAsBytes();
      bytes.last ^= 1;
      await archive.writeAsBytes(bytes);
      return true;
    },
  );
  restoreTest(
    'restores v5 attachments with the same basename by ID',
    [sharedA, sharedB],
    version: 5,
    decide: unexpectedDecision,
  );
}
