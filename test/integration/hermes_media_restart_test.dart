// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

const _id = '11111111-1111-4111-8111-111111111111';
const _version = HermesMediaAssetVersion(
  '22222222-2222-4222-8222-222222222222',
  1,
);
const _remote = HermesMediaRemoteIdentity(
  accountGeneration: _id,
  gatewayGeneration: _id,
  deviceId: _id,
  deviceGeneration: _id,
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
  test(
    'SQLCipher reopen preserves upload and cancel debt with the encrypted file',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'hermes-transfer-restart-',
      );
      final previousPaths = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _Paths(root.path);
      const secure = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            secure,
            (call) async =>
                // Only the database key exists, no restore journal.
                '${(call.arguments as Map)['key']}'.contains('encryption_key')
                ? '12' * 32
                : null,
          );
      final identity = LocalDataIdentity.authenticated(
        'synthetic-transfer-restart',
      );
      var db = AppDatabase(identity: identity);
      var repository = DriftHermesMessengerRepository(db);
      HermesMediaVaultPort makeVault() => repository.createMediaVault(
        identity: identity,
        admission: LocalDataWorkAdmissionBarrier(identity),
        exports: LocalDataExportOperationBarrier(),
        isCurrent: () => true,
      );
      var vault = makeVault();
      addTearDown(() async {
        await vault.quiesce();
        await db.close();
        await HermesMediaVault.releaseClosedPartition(identity);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(secure, null);
        PathProviderPlatform.instance = previousPaths;
        AppDirectories.clearCache();
        await root.delete(recursive: true);
      });
      Future<void> reopen() async {
        await vault.quiesce();
        await db.close();
        await HermesMediaVault.releaseClosedPartition(identity);
        db = AppDatabase(identity: identity);
        repository = DriftHermesMessengerRepository(db);
        vault = makeVault();
        await vault.recover();
        await repository.recoverInterruptedOutbox();
      }

      await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: _id,
          registeredRecipientId: _id,
          registeredDeviceGeneration: _id,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: null,
        ),
      );
      await repository.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: _id,
          gateways: [
            HermesTopologyGateway(
              gatewayId: _id,
              channels: [
                HermesTopologyChannel(
                  channelId: _id,
                  displayName: 'Synthetic',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      final conversation = (await repository.findConversationId(
        gatewayId: _id,
        channelId: _id,
      ))!;
      final write = await vault.beginStore(
        const HermesMediaStoreIntent(
          version: _version,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: 'Synthetic.txt',
          size: 3,
        ),
      );
      await write.write(Stream.value([1, 2, 3]));
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      await write.close();
      final attempt = (await repository.claimEligibleOutboxAttempts(
        _id,
      )).attempts.single;
      final transfer = (await repository.prepareOutboundMedia(
        outbox: attempt,
        identity: _remote,
      ))!;
      expect(
        await repository.beginMediaRemoteAction(attempt, transfer),
        isTrue,
      );
      await reopen();
      final recovered = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(recovered.mediaActionId, transfer.mediaActionId);
      expect(recovered.identity, _remote);
      expect(recovered.state, HermesMediaTransferState.outcomeUnknown);
      expect(recovered.fence, greaterThan(transfer.fence));
      expect(
        await repository.finishOutboundMedia(
          outbox: attempt,
          transfer: transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: _id,
        ),
        isFalse,
      );
      final retry = (await repository.claimEligibleOutboxAttempts(
        _id,
      )).attempts.single;
      expect(retry.clientMessageId, queued.clientMessageId);
      final prepared = (await repository.prepareOutboundMedia(
        outbox: retry,
        identity: _remote,
      ))!;
      expect(prepared.remoteStartedAt, recovered.remoteStartedAt);
      await repository.cancelMessage(queued.localMessageId);
      final cancel = (await repository.claimMediaCancellations(
        _id,
        _remote,
      )).single;
      await reopen();
      expect(
        await repository.finishMediaCancellation(cancel, cancelled: true),
        isFalse,
      );
      final cancelRetry = (await repository.claimMediaCancellations(
        _id,
        _remote,
      )).single;
      expect(cancelRetry.transfer.mediaActionId, transfer.mediaActionId);
      expect(
        await repository.finishMediaCancellation(cancelRetry, cancelled: true),
        isTrue,
      );
      final read = await vault.openVerifiedRead(_version);
      expect(await read.plaintext.expand((chunk) => chunk).toList(), [1, 2, 3]);
      await read.close();
      expect(
        (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.cancelled,
      );
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.cancelled,
      );
    },
  );
}
