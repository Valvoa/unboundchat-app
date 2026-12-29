// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('paired Guest media survives reopen without an account', () async {
    const identity = LocalDataIdentity.guest();
    final root = await Directory.systemTemp.createTemp('e2e-guest-media-');
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    AppDirectories.clearCache();
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? '12' * 32 : null,
        );
    final db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final repository = DriftHermesMessengerRepository(db);
    final admission = LocalDataWorkAdmissionBarrier(identity);
    final exports = LocalDataExportOperationBarrier();
    addTearDown(() async {
      await HermesMediaVault.quiescePartition(identity);
      await db.close();
      await HermesMediaVault.releaseClosedPartition(identity);
      PathProviderPlatform.instance = oldPaths;
      AppDirectories.clearCache();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    expect(
      () => repository.createMediaVault(
        identity: identity,
        admission: admission,
        exports: exports,
        isCurrent: () => true,
      ),
      throwsStateError,
    );
    HermesMediaVaultPort open() => repository.createMediaVault(
      identity: identity,
      allowGuestE2e: true,
      admission: admission,
      exports: exports,
      isCurrent: () => true,
    );
    final first = open();
    const version = HermesMediaAssetVersion(
      '11111111-1111-4111-8111-111111111111',
      1,
    );
    final write = await first.beginStore(
      const HermesMediaStoreIntent(
        version: version,
        direction: HermesMessageDirection.outbound,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'Synthetic',
        size: 3,
      ),
    );
    await write.write(Stream.value([1, 2, 3]));
    await write.close();
    await first.quiesce();
    final reopened = open();
    expect(await reopened.readVerifiedBytes(version), [1, 2, 3]);
    await reopened.quiesce();
  });
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}
