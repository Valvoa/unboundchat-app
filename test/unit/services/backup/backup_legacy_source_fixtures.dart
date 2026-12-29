// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

void _registerLegacySourceTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
}) {
  for (final kind in ['attachment', 'project_vault']) {
    for (final layout in [
      'account',
      'guest',
      'relative',
      'guest_relative',
      'app_relative',
      'canonical',
      'foreign',
      'outside',
      'traversal',
      'absolute_traversal',
      'link',
      'missing',
      'old_install',
      'old_documents',
      'cache',
      'temp',
      'guest_foreign',
      'parent_link',
      'workspace_account',
      'workspace_guest',
      'workspace_relative',
      'workspace_foreign',
      'mapped_project',
      'mapped_agent',
    ]) {
      test('legacy source $kind $layout', () async {
        final identity = layout == 'guest_foreign'
            ? const LocalDataIdentity.guest()
            : LocalDataIdentity.authenticated('legacy-owner');
        var device = temporaryRoot();
        if (layout == 'canonical') {
          final real = await Directory(
            p.join(device.path, 'real-device'),
          ).create();
          final alias = await Link(
            p.join(device.path, 'alias-device'),
          ).create(real.path);
          device = Directory(alias.path);
        }
        await destination(device, identity, null);
        final app = await AppDirectories.getAppDataDirectory();
        final folder = kind == 'attachment' ? 'attachments' : 'project_vaults';
        final root = p.join(app.path, folder);
        final account = p.join(root, 'accounts', identity.namespace);
        var path = p.join(account, 'project', 'sentinel-private.txt');
        if (layout == 'guest' || layout == 'guest_relative') {
          path = p.join(root, 'project', 'sentinel-private.txt');
        } else if (layout == 'foreign' || layout == 'guest_foreign') {
          path = p.join(
            root,
            'accounts',
            'another-owner',
            'sentinel-private.txt',
          );
        } else if (layout == 'outside' || layout == 'traversal') {
          path = p.join(temporaryRoot().path, 'sentinel-private.txt');
        }
        if ([
          'old_install',
          'old_documents',
          'cache',
          'temp',
        ].contains(layout)) {
          path = p.join(
            temporaryRoot().path,
            layout,
            folder,
            'sentinel-private.txt',
          );
        }
        if (layout.startsWith('workspace_')) {
          final ownerRoot = layout == 'workspace_guest'
              ? p.join(app.path, 'workspace_v2', 'guest')
              : p.join(
                  app.path,
                  'workspace_v2',
                  'accounts',
                  layout == 'workspace_foreign'
                      ? 'another-owner'
                      : identity.namespace,
                );
          path = p.join(ownerRoot, 'project', 'sentinel-private.txt');
        }
        if (layout == 'mapped_project' || layout == 'mapped_agent') {
          path = p.join(
            app.path,
            layout == 'mapped_project' ? 'project_vaults' : 'agent_workspaces',
            'accounts',
            identity.namespace,
            'project',
            'sentinel-private.txt',
          );
        }
        final file = File(path);
        await file.parent.create(recursive: true);
        if (layout != 'missing') {
          await file.writeAsString('private-source-bytes');
        }
        var locator = path;
        if (layout == 'relative') {
          locator = './${p.relative(path, from: account)}';
        }
        if (layout == 'guest_relative') locator = p.relative(path, from: root);
        if (layout == 'app_relative') {
          locator = './${p.relative(path, from: app.path)}';
        }
        if (layout == 'workspace_relative') {
          locator = p.relative(path, from: app.path);
        }
        if (layout == 'canonical') locator = await file.resolveSymbolicLinks();
        if (layout == 'traversal') locator = p.relative(path, from: account);
        if (layout == 'absolute_traversal') {
          locator = '$account/../../../../sentinel-private.txt';
        }
        if (layout == 'link') {
          final target = File(p.join(temporaryRoot().path, 'outside-private'));
          await target.writeAsString('must-never-export');
          await file.delete();
          await Link(path).create(target.path);
        }
        if (layout == 'parent_link') {
          final outside = await Directory(
            p.join(temporaryRoot().path, 'linked-parent'),
          ).create();
          await File(
            p.join(outside.path, 'sentinel-private.txt'),
          ).writeAsString('must-never-export');
          await file.parent.delete(recursive: true);
          await Link(file.parent.path).create(outside.path);
        }
        final db = database();
        if (kind == 'attachment') {
          final conversation = await insertTestConversation(db);
          final message = await insertTestMessage(
            db,
            conversationId: conversation.id,
          );
          await db.customStatement(
            "INSERT INTO attachments (message_id,file_path,file_name,type,file_size) VALUES (?,?,'private-name','document',20)",
            [message.id, locator],
          );
        } else {
          final project = await db
              .into(db.projects)
              .insert(ProjectsCompanion.insert(name: 'private-project'));
          await db
              .into(db.projectFiles)
              .insert(
                ProjectFilesCompanion.insert(
                  projectId: project,
                  filePath: locator,
                  fileName: 'private-name',
                  kind: ProjectFileKind.document,
                  fileSize: 20,
                ),
              );
        }
        if (layout == 'workspace_account') {
          // The same native blob is also promised by workspace capture, as on
          // the phone: that phase passes before attachment source capture.
          await db.customStatement(
            "INSERT INTO workspace_files (file_uuid,scope,path,name,kind,size_bytes,storage_path,origin) VALUES ('44444444-4444-4444-8444-444444444444','home','a.txt','a.txt','document',20,'project/sentinel-private.txt','user')",
          );
          await db.customStatement(
            "INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,size_bytes,actor) VALUES (1,1,'project/sentinel-private.txt',20,'user')",
          );
        }
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await backup().createBackup(
          customPath: temporaryRoot().path,
        );
        expect(result.success, isTrue, reason: result.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
        );
        final zip = ZipDecoder().decodeBytes(archive);
        final prefix = '$folder/';
        final exported = zip.files.where(
          (file) => file.name.startsWith(prefix),
        );
        final denied = [
          'foreign',
          'outside',
          'traversal',
          'absolute_traversal',
          'link',
          'old_install',
          'old_documents',
          'cache',
          'temp',
          'guest_foreign',
          'parent_link',
          'workspace_foreign',
        ].contains(layout);
        expect(exported, hasLength(denied || layout == 'missing' ? 0 : 1));
        if (!denied && layout != 'missing') {
          expect(
            utf8.decode(exported.single.content as List<int>),
            'private-source-bytes',
          );
          if (kind == 'project_vault') {
            expect(
              exported.single.name,
              endsWith('project/sentinel-private.txt'),
            );
          }
        }
        if (denied) {
          final events = lines.where(
            (line) => line.contains('backup.source_skipped.degraded'),
          );
          expect(events, hasLength(1));
          expect(events.single, contains('sourceKind=$kind'));
          expect(events.single, contains('count=1'));
          final reason = (layout == 'foreign' || layout == 'workspace_foreign')
              ? 'other_account'
              : layout == 'guest_foreign'
              ? 'guest_accounts_child'
              : layout == 'link' || layout == 'parent_link'
              ? 'linked_source'
              : 'literal_outside_root';
          expect(events.single, contains('reason=$reason'));
        }
        final diagnostics = lines.join('\n');
        expect(diagnostics, isNot(contains('sentinel-private')));
        expect(diagnostics, isNot(contains('private-source-bytes')));
      });
    }
  }
  test(
    'legacy source vault collision restores both owned layouts and revisions',
    () async {
      final identity = LocalDataIdentity.authenticated('legacy-owner');
      await destination(temporaryRoot(), identity, null);
      final app = await AppDirectories.getAppDataDirectory();
      final root = p.join(app.path, 'project_vaults');
      final current = p.join(root, 'accounts', identity.namespace);
      final db = database();
      final project = await db
          .into(db.projects)
          .insert(ProjectsCompanion.insert(name: 'Vault'));
      for (final (base, bytes) in [(root, 'legacy'), (current, 'current')]) {
        final source = File(p.join(base, 'project', 'same.txt'));
        await source.parent.create(recursive: true);
        await source.writeAsString(bytes);
        final id = await db
            .into(db.projectFiles)
            .insert(
              ProjectFilesCompanion.insert(
                projectId: project,
                filePath: source.path,
                fileName: 'same.txt',
                kind: ProjectFileKind.document,
                fileSize: bytes.length,
              ),
            );
        await db.customStatement(
          'INSERT INTO project_file_revisions (project_file_id,revision_number,file_path,file_size) VALUES (?,1,?,?)',
          [id, source.path, bytes.length],
        );
      }
      final result = await backup().createBackup(
        customPath: temporaryRoot().path,
      );
      expect(result.success, isTrue, reason: result.error);
      final archive = await BackupEncryptionService().extractBackupData(
        fileData: await File(result.filePath!).readAsBytes(),
      );
      final zip = ZipDecoder().decodeBytes(archive);
      expect(
        zip.files.where((f) => f.name.startsWith('project_vaults/')),
        hasLength(2),
      );
      final otherDevice = await Directory(
        p.join(temporaryRoot().path, 'restored-device'),
      ).create();
      await destination(otherDevice, identity, null);
      final restored = await backup().restoreFromFile(
        filePath: result.filePath!,
      );
      expect(restored.success, isTrue, reason: restored.error);
      final installed = await AppDatabase.getDatabaseFile(identity: identity);
      await AppDatabase.inspectFileReadOnly(installed, (restoredDb) async {
        for (final table in ['project_files', 'project_file_revisions']) {
          final rows = await restoredDb
              .customSelect('SELECT file_path FROM $table ORDER BY id')
              .get();
          expect(rows, hasLength(2));
          expect(
            await File(rows[0].read<String>('file_path')).readAsString(),
            'legacy',
          );
          expect(
            await File(rows[1].read<String>('file_path')).readAsString(),
            'current',
          );
        }
      }, encryptedIdentity: identity);
    },
  );
}
