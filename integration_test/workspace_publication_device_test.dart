// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import 'diagnostic_package_guard.dart';

const _syntheticPdf =
    '%PDF-1.4\n'
    '1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'
    '2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n'
    '3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 72 72] >>\nendobj\n'
    'xref\n0 4\n0000000000 65535 f \n0000000009 00000 n \n'
    '0000000058 00000 n \n0000000115 00000 n \n'
    'trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n184\n%%EOF\n';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await requireDiagnosticPackage();
    expect(Platform.isAndroid, isTrue);
  });

  testWidgets('real app paths publish and import an agent PDF attachment', (
    tester,
  ) async {
    // The database is synthetic; directories and publication locks are real.
    // No application startup, model, credentials or network is needed.
    const identity = LocalDataIdentity.guest();
    final admission = LocalDataWorkAdmissionBarrier(identity);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final storage = await WorkspaceStoragePaths.forIdentity(
      identity,
      admission: admission,
    );
    final files = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );
    final cache = await AppDirectories.getCacheDirectory(identity: identity);
    final picked = await cache.createTemp('workspace-device-proof-');
    final ownedUuids = <String>[];
    try {
      final app = await AppDirectories.getAppDataDirectory();
      final documents = await getApplicationDocumentsDirectory();
      final aliased = !p.equals(
        documents.path,
        await documents.resolveSymbolicLinks(),
      );
      // This flag proves whether the diagnostic ran through Android's alias.
      // No private directory names are emitted.
      // ignore: avoid_print
      print('workspace_device_documents_aliased=$aliased');
      expect(app.path, documents.path);
      expect(p.isWithin(app.path, storage.root.path), isTrue);
      final lock = await AppDirectories.getWorkspacePublicationLockFile(
        identity: identity,
        stripe: 0,
      );
      expect(p.isWithin(await app.resolveSymbolicLinks(), lock.path), isTrue);

      const home = WorkspaceScopeBinding();
      final csv = WorkspacePath.parse('/home/device-proof.csv');
      final entry = await files.writeText(
        home,
        csv,
        'name,value\nproof,1\n',
        actor: WorkspaceActor.agent,
      );
      ownedUuids.add(entry.fileUuid);
      expect(
        await files.readBytes(home, csv),
        utf8.encode('name,value\nproof,1\n'),
      );

      await db.customStatement(
        "INSERT INTO conversations (id, title) VALUES (1, 'Synthetic proof')",
      );
      const chat = WorkspaceScopeBinding(conversationId: 1);
      final pdfBytes = utf8.encode(_syntheticPdf);
      final pdf = File(p.join(picked.path, 'synthetic.pdf'));
      await pdf.writeAsBytes(pdfBytes, flush: true);
      // Goes through DriftWorkspaceFileStore.importFile with the facade's
      // exact arguments: chat scope, attachment path, picked source, MIME,
      // user actor and copy mode. No model call or network is needed.
      final imported = await files.importFile(
        chat,
        WorkspacePath.parse('/chat/attachments/synthetic.pdf'),
        pdf.path,
        mimeType: 'application/pdf',
        actor: WorkspaceActor.user,
        mode: WorkspaceImportMode.copy,
      );
      ownedUuids.add(imported.fileUuid);
      expect(await files.readBytes(chat, imported.path), pdfBytes);
      final localPath = await files.localPathFor(chat, imported.path);
      expect(localPath, isNotNull);
      expect(p.isWithin(app.path, localPath!), isTrue);
      expect(await File(localPath).readAsBytes(), pdfBytes);
      final legacyRoot = await AppDirectories.getAgentWorkspacesDirectory(
        identity: identity,
      );
      final legacyDirectory = await legacyRoot.createTemp(
        'device-legacy-proof-',
      );
      try {
        final legacy = await File(
          p.join(legacyDirectory.path, 'legacy.pdf'),
        ).writeAsBytes(pdfBytes);
        await db.customStatement(
          "INSERT INTO workspace_files (file_uuid,scope,conversation_id,path,name,kind,size_bytes,storage_path,origin,legacy_agent_workspace_file_id) VALUES (?,'chat',1,'attachments/legacy.pdf','legacy.pdf','document',?,?,'user',1)",
          [
            'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
            pdfBytes.length,
            legacy.path,
          ],
        );
        final pointer = await files.localPathFor(
          chat,
          WorkspacePath.parse('/chat/attachments/legacy.pdf'),
        );
        expect(pointer, legacy.path);
        expect(await File(pointer!).readAsBytes(), pdfBytes);
      } finally {
        await legacyDirectory.delete(recursive: true);
      }
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    } finally {
      // Retire only this test's settled blobs. Permanent lock inodes stay put.
      await storage.deleteChatBlobs(ownedUuids);
      await picked.delete(recursive: true);
      await admission.closeAndWait();
      await db.close();
    }
  });
}
