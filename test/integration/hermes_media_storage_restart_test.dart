// SPDX-License-Identifier: MIT
// This watchdog guards real disk I/O and cleanup, not a product deadline.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

import '../helpers/joined_test_body.dart';
import '../helpers/native_test_deadlines.dart';

// A runner timeout does not bound tear-down. Do not remove files or mocks
// unless their original body and every native owner have actually settled.
Future<T> _join<T>(Future<T> work, String step) => joinNativeWork(
  work,
  within: const Duration(minutes: 1),
  what: 'media restart: $step',
);

final class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final phase in [
    'renamed',
    'complete-partial',
    'truncated-partial',
    'missing-staging',
    'corrupt-ready',
    'missing-ready',
    'ambiguous',
    'interrupted-before-write',
    'interrupted-after-write',
  ]) {
    test(
      phase.startsWith('interrupted')
          ? 'restart fixture releases its lease when $phase loses its wait'
          : 'encrypted disk restart recovers $phase without a false saved receipt',
      () {
        final bodyOwner = JoinedTestBody();
        return bodyOwner.run(() async {
          final root = await _join(
            Directory.systemTemp.createTemp('hermes-storage-restart-'),
            'setup temporary directory',
          );
          AppDirectories.clearCache();
          final previousPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _Paths(root.path);
          const secure = MethodChannel(
            'plugins.it_nomads.com/flutter_secure_storage',
          );
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                secure,
                (call) async =>
                    // Only the database key exists, no restore journal.
                    '${(call.arguments as Map)['key']}'.contains(
                      'encryption_key',
                    )
                    ? '12' * 32
                    : null,
              );
          final identity = LocalDataIdentity.authenticated('synthetic-restart');
          const version = HermesMediaAssetVersion(
            '22222222-2222-4222-8222-222222222222',
            1,
          );
          var db = AppDatabase(identity: identity);
          var repository = DriftHermesMessengerRepository(db);
          HermesMediaVaultPort createVault() => repository.createMediaVault(
            identity: identity,
            admission: LocalDataWorkAdmissionBarrier(identity),
            exports: LocalDataExportOperationBarrier(),
            isCurrent: () => true,
          );
          var vault = createVault();
          HermesMediaWriteOperation? activeWrite;
          HermesMediaReadLease? activeRead;
          addTearDown(() async {
            await _join(bodyOwner.join(), 'original body settlement');
            if (activeRead != null) {
              await _join(activeRead.close(), 'read lease close');
            }
            if (activeWrite != null) {
              await _join(activeWrite.close(), 'write lease close');
            }
            await _join(db.close(), 'teardown database close');
            await _join(
              HermesMediaVault.releaseClosedPartition(identity),
              'teardown partition release',
            );
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(secure, null);
            AppDirectories.clearCache();
            PathProviderPlatform.instance = previousPaths;
            await _join(
              root.delete(recursive: true),
              'temporary directory delete',
            );
          });
          final channel = await _join(
            repository.bindChannel(
              gatewayId: 'synthetic-gateway',
              localDeviceId: '11111111-1111-4111-8111-111111111111',
              channelId: 'synthetic-channel',
              displayName: 'Synthetic',
            ),
            'setup channel and database open',
          );
          await _join(
            repository.queueText(
              conversationId: channel.conversationId,
              text: 'Synthetic caption',
            ),
            'setup caption',
          );
          final write = await _join(
            vault.beginStore(
              const HermesMediaStoreIntent(
                version: version,
                direction: HermesMessageDirection.outbound,
                kind: HermesMediaKind.document,
                mimeType: 'text/plain',
                displayName: 'Synthetic',
                size: 3,
              ),
            ),
            'setup media write',
          );
          activeWrite = write;
          if (phase == 'interrupted-before-write') {
            await _loseHeldWait();
            return;
          }
          await _join(
            write.write(Stream.value([1, 2, 3])),
            'initial media write',
          );
          if (phase == 'interrupted-after-write') {
            await _loseHeldWait();
            return;
          }
          final binding = await db
              .customSelect(
                'SELECT id,channel_binding_id FROM hermes_message_bindings',
              )
              .getSingle();
          await db.customStatement(
            "INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,"
            "channel_binding_id,direction,media_action_id,transfer_state,cancel_state,created_at,updated_at) "
            "VALUES ('upload',?,?,1,?,'outbound','33333333-3333-4333-8333-333333333333','pending','none',1,1)",
            [
              binding.read<int>('id'),
              version.assetId,
              binding.read<int>('channel_binding_id'),
            ],
          );
          await write.close();
          final directory = await AppDirectories.getHermesMediaDirectory(
            identity: identity,
          );
          final file = File(p.join(directory.path, '${version.assetId}.uhm'));
          final partial = File(
            p.join(directory.path, '${version.assetId}.part'),
          );
          if (!phase.endsWith('ready')) {
            await db.customStatement(
              "UPDATE hermes_media_assets SET state='staging',plaintext_sha256=NULL,"
              'local_ciphertext_size=NULL,local_ciphertext_sha256=NULL,envelope_version=NULL,key_version=NULL',
            );
          }
          if (phase.contains('partial')) await file.rename(partial.path);
          if (phase == 'truncated-partial') {
            await partial.writeAsBytes([1, 2], flush: true);
          }
          if (phase.startsWith('missing')) await file.delete();
          if (phase == 'corrupt-ready') {
            await file.writeAsBytes([1, 2], flush: true);
          }
          if (phase == 'ambiguous') await file.copy(partial.path);
          await _join(db.close(), 'restart database close');
          await _join(
            HermesMediaVault.releaseClosedPartition(identity),
            'restart partition release',
          );
          db = AppDatabase(identity: identity);
          repository = DriftHermesMessengerRepository(db);
          vault = createVault();
          if (phase == 'ambiguous') {
            await expectLater(vault.recover(), throwsStateError);
            expect(
              (await repository.readMediaAsset(version))!.state,
              HermesMediaAssetState.staging,
            );
            expect(await file.exists(), isTrue);
            expect(await partial.exists(), isTrue);
          } else {
            await _join(vault.recover(), 'media recovery');
            final valid = phase == 'renamed' || phase == 'complete-partial';
            expect(
              (await repository.readMediaAsset(version))!.state,
              valid
                  ? HermesMediaAssetState.ready
                  : HermesMediaAssetState.unavailable,
            );
            if (valid) {
              final lease = await vault.openVerifiedRead(version);
              activeRead = lease;
              expect(await lease.plaintext.expand((bytes) => bytes).toList(), [
                1,
                2,
                3,
              ]);
              await lease.close();
              expect(await partial.exists(), isFalse);
            }
          }
          final link = await db
              .customSelect(
                'SELECT local_disposition FROM hermes_message_media',
              )
              .getSingle();
          expect(link.readNullable<String>('local_disposition'), isNull);
        });
      },
    );
  }
}

// Deterministically abandon the continuation at a held step, as a body
// timeout does. The acquired native lease must still be closed by teardown.
Future<void> _loseHeldWait() async {
  final held = Completer<void>();
  try {
    await expectLater(
      held.future.timeout(Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
  } finally {
    held.complete();
  }
}
