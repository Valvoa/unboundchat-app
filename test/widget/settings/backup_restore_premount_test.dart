// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart'
    show RestoreSource;
import 'package:unboundchat/features/settings/presentation/screens/restore_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/backup_progress_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/providers/pending_backup_restore.dart';
import 'package:unboundchat/shared/widgets/backup_restore_completion_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/backup_restore_fixture.dart';
import '../../helpers/mock_settings_backup_controller.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  testWidgets('retiring progress before mount cancels a held legacy restore', (
    tester,
  ) async {
    final fixture = BackupRestoreFixture();
    final ready = ValueNotifier(true);
    var showRestore = true;
    addTearDown(ready.dispose);
    final controller = MockSettingsBackupController();
    final observer = _RetireProgressOnPush(ready);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    late Zone io;
    late File imported;
    late File retry;
    late Directory staging;
    late Completer<RestorePartialPreview> consentRequested;
    late Completer<bool?> consentSettled;
    late Completer<void> importReleased;
    await tester.runAsync(() async {
      io = Zone.current;
      consentRequested = Completer<RestorePartialPreview>();
      consentSettled = Completer<bool?>();
      importReleased = Completer<void>();
      await fixture.initialize();
      addTearDown(fixture.close);
      const identity = LocalDataIdentity.guest();
      await fixture.destination(
        Directory('${fixture.root.path}/source'),
        identity,
      );
      imported = await _writeLegacyImport(fixture);
      retry = await imported.copy('${fixture.root.path}/retry.unboundbackup');
      final destination = '${fixture.root.path}/destination';
      await fixture.destination(
        Directory(destination),
        identity,
        useProductionHooks: true,
      );
      await insertTestConversation(
        fixture.container.read(databaseProvider),
        title: 'Destination sentinel',
      );
      staging = Directory('$destination/tmp/unboundchat_backup/guest');
    });

    var releases = 0;
    RestoreCancellationToken? token;
    Future<RestoreResult>? core;
    when(controller.pickBackupFile).thenAnswer(
      (_) async => SettingsImportedBackupFile.owned(
        filePath: imported.path,
        cleanup: () => io.run(() async {
          await imported.delete();
          releases++;
          importReleased.complete();
        }),
      ),
    );
    when(
      () => controller.isBackupFileEncrypted(imported.path),
    ).thenAnswer((_) async => false);
    when(
      () => controller.restoreFromFile(
        filePath: imported.path,
        onProgress: any(named: 'onProgress'),
        cancellationToken: any(named: 'cancellationToken'),
        confirmPartialRestore: any(named: 'confirmPartialRestore'),
      ),
    ).thenAnswer((invocation) {
      final confirm =
          invocation.namedArguments[#confirmPartialRestore]
              as RestorePartialConfirmation;
      token =
          invocation.namedArguments[#cancellationToken]
              as RestoreCancellationToken;
      final operation = io.run(
        () => fixture.backup.restoreFromFile(
          filePath: imported.path,
          cancellationToken: token,
          confirmPartialRestore: (preview) async {
            final decision = confirm(preview);
            consentRequested.complete(preview);
            final approved = await decision;
            consentSettled.complete(approved);
            return approved;
          },
        ),
      );
      core = operation;
      return operation;
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsBackupControllerProvider.overrideWithValue(controller),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorObservers: [observer],
          builder: (_, child) => ValueListenableBuilder<bool>(
            valueListenable: ready,
            builder: (_, ready, _) => ready
                ? child!
                : const Scaffold(body: Text('Navigator retired')),
          ),
          home: BackupRestoreCompletionHost(
            child: Builder(
              builder: (_) => showRestore
                  ? const RestoreScreen(source: RestoreSource.file)
                  : const Scaffold(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final graph = ProviderScope.containerOf(
      tester.element(find.byType(RestoreScreen)),
    );
    final identity = graph.read(localDataIdentityProvider);
    const bound = Duration(seconds: 10);

    try {
      await tester.tap(
        find.widgetWithText(CtaButton, AppLocalizationsEn().restore),
      );
      await tester.idle();
      expect(observer.route, isNotNull);
      expect(observer.route!.subtreeContext, isNull);

      await tester.runAsync(() async {
        final preview = await consentRequested.future.timeout(bound);
        expect(preview.omissions.single.fileName, 'missing.bin');
        final decoded = await staging
            .list()
            .where(
              (entry) =>
                  entry is Directory &&
                  entry.uri.pathSegments.any((s) => s.startsWith('decode-')),
            )
            .toList();
        expect(decoded, hasLength(1));
        final entries = await Directory(
          '${decoded.single.path}/entries',
        ).list().where((entry) => entry is File).cast<File>().toList();
        expect(entries.any((file) => file.lengthSync() > 4096), isTrue);
        expect(imported.existsSync(), isTrue);
        final competing = await fixture.backup.restoreFromFile(
          filePath: retry.path,
        );
        expect(competing.errorType, BackupErrorType.fileAccessDenied);
      });

      await tester.pumpAndSettle();
      expect(observer.route!.navigator, isNull);
      expect(find.byType(BackupProgressDialog<RestoreResult>), findsNothing);
      expect(graph.read(localDataIdentityProvider), identity);
      expect(
        graph.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.ready,
      );
      final result = await tester.runAsync(() async {
        final settled = await consentSettled.future
            .then((decision) => (settled: true, decision: decision))
            .timeout(bound, onTimeout: () => (settled: false, decision: null));
        final outcome = settled.settled ? await core!.timeout(bound) : null;
        return (settled: settled, outcome: outcome);
      });
      expect(
        result?.settled.settled,
        isTrue,
        reason:
            'Consent did not settle after the progress route retired before mount',
      );
      expect(result?.settled.decision, isNull);
      expect(result?.outcome?.errorType, BackupErrorType.cancelled);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await importReleased.future.timeout(bound);
        expect(releases, 1);
        expect(imported.existsSync(), isFalse);
        expect(await staging.list().toList(), isEmpty);
        final retained = await fixture.database
            .select(fixture.database.conversations)
            .getSingle();
        expect(retained.title, 'Destination sentinel');
        var retries = 0;
        final next = await fixture.backup.restoreFromFile(
          filePath: retry.path,
          confirmPartialRestore: (_) async {
            retries++;
            return false;
          },
        );
        expect(retries, 1);
        expect(next.errorType, BackupErrorType.cancelled);
        expect(await staging.list().toList(), isEmpty);
      });
      final pending = graph.read(pendingBackupRestoreProvider);
      expect(pending?.result?.errorType, BackupErrorType.cancelled);
      expect(pending?.presentationOpen, isFalse);
      expect(
        lines.where(
          (line) => line.contains(
            'event=${LogEvents.backupRestoreCancelled.id} backupErrorType=cancelled',
          ),
        ),
        hasLength(1),
      );
      showRestore = false;
      ready.value = true;
      await tester.pumpAndSettle();
      expect(graph.read(pendingBackupRestoreProvider), isNull);
    } finally {
      // Allow the pinned implementation to clean up after the red assertion.
      token?.cancel();
      if (core != null) {
        await tester.runAsync(() async => core!.timeout(bound));
        await tester.pumpAndSettle();
      }
    }
  });
}

class _RetireProgressOnPush extends NavigatorObserver {
  _RetireProgressOnPush(this.ready);

  final ValueNotifier<bool> ready;
  ModalRoute<RestoreResult>? route;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute<RestoreResult>) {
      this.route = route;
      ready.value = false;
    }
  }
}

Future<File> _writeLegacyImport(BackupRestoreFixture fixture) async {
  final database = fixture.database;
  final conversation = await insertTestConversation(database);
  final message = await insertTestMessage(
    database,
    conversationId: conversation.id,
  );
  await database
      .into(database.attachments)
      .insert(
        AttachmentsCompanion.insert(
          messageId: message.id,
          filePath: '/synthetic/missing.bin',
          fileName: 'missing.bin',
          type: AttachmentType.document,
          fileSize: 1,
        ),
      );
  final snapshot = File('${fixture.root.path}/source.sqlite');
  await database.createConsistentSnapshot(snapshot);
  final bytes = await snapshot.readAsBytes();
  await snapshot.delete();
  final manifest = BackupManifest(
    version: 1,
    appVersion: '1.0.0',
    createdAt: DateTime.utc(2025),
    platform: 'linux',
    schemaVersion: 7,
    statistics: BackupStatistics(
      foldersCount: 0,
      systemPromptsCount: 0,
      conversationsCount: 1,
      messagesCount: 1,
      attachmentsCount: 0,
      attachmentsSizeBytes: 0,
      databaseSizeBytes: bytes.length,
    ),
    checksums: {'database': await BackupFileService().calculateChecksum(bytes)},
  ).toJson()..remove('settings_included');
  final archive = Archive()
    ..addFile(
      ArchiveFile.bytes('manifest.json', utf8.encode(jsonEncode(manifest))),
    )
    ..addFile(ArchiveFile.bytes('database.sqlite', bytes))
    ..addFile(ArchiveFile.bytes('api_keys.json.enc', []))
    ..addFile(ArchiveFile.bytes('preferences.json', utf8.encode('{}')));
  final wrapped = BackupEncryptionService().createUnencryptedBackup(
    archiveData: Uint8List.fromList(ZipEncoder().encode(archive)),
  );
  return File(
    '${fixture.root.path}/import.unboundbackup',
  ).writeAsBytes(wrapped);
}
