// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

final class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => '$path/cache';
}

final class _Interaction implements TrustedPlatformInteractionRunner {
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) =>
      action();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late HermesMediaVaultPort vault;
  late HermesMediaPicker picker;
  late List<String> logs;
  final identity = LocalDataIdentity.authenticated('synthetic-bytes-import');
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    await Directory('build').create(recursive: true);
    root = await Directory('build').createTemp('hermes-bytes-');
    final oldPaths = PathProviderPlatform.instance;
    addTearDown(() => PathProviderPlatform.instance = oldPaths);
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? '12' * 32 : null,
        );
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final repository = DriftHermesMessengerRepository(db);
    vault = repository.createMediaVault(
      identity: identity,
      admission: LocalDataWorkAdmissionBarrier(identity),
      exports: LocalDataExportOperationBarrier(),
      isCurrent: () => true,
    );
    picker = HermesMediaPicker(
      vault: vault,
      platformInteractions: _Interaction(),
      files: FilePickerService(
        identity: identity,
        platformInteractions: _Interaction(),
      ),
    );
  });

  tearDown(() async {
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    AppDirectories.clearCache();
    await root.delete(recursive: true);
    AppLogger.instance.clearSessionSink();
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'bytes use the picked-file vault, verified read and draft lifetime',
    () async {
      final bytes = utf8.encode('column\tvalue\nΩ 😀\t42');
      final release = Completer<void>();
      final staged = Completer<HermesStoredMedia>();
      var settled = false;
      final import = picker
          .importBytesAndUse(
            bytes: bytes,
            name: 'message.txt',
            mimeType: 'text/plain',
            kind: HermesMediaKind.document,
            isCurrent: () => true,
            onCancel: () => release.complete(),
            use: (asset) async {
              staged.complete(asset);
              await release.future;
            },
          )
          .whenComplete(() => settled = true);
      final asset = await staged.future;
      expect(asset.kind, HermesMediaKind.document);
      expect(asset.mimeType, 'text/plain');
      expect(asset.displayName, 'message.txt');
      expect(asset.size, bytes.length);
      await vault.collectUnused();
      expect(await vault.readVerifiedBytes(asset.version), bytes);
      expect(settled, isFalse, reason: 'the tray still owns the vault hold');
      release.complete();
      await import;
      expect(settled, isTrue);
    },
  );

  test('stale bytes import never hands off an asset', () async {
    var used = false;
    await picker.importBytesAndUse(
      bytes: utf8.encode('synthetic text'),
      name: 'message.txt',
      mimeType: 'text/plain',
      kind: HermesMediaKind.document,
      isCurrent: () => false,
      onCancel: () {},
      use: (_) async => used = true,
    );
    expect(used, isFalse);
  });

  for (final size in [256 * 1024 + 1, 300 * 1024, 512 * 1024 + 17]) {
    test(
      'byte import of $size bytes preserves integrity and draft hold',
      () async {
        final bytes = Uint8List.fromList(
          List.generate(size, (index) => index % 251),
        );
        late HermesMediaAssetVersion version;
        await picker.importBytesAndUse(
          bytes: bytes,
          name: 'message.txt',
          mimeType: 'text/plain',
          kind: HermesMediaKind.document,
          isCurrent: () => true,
          onCancel: () => fail('Current draft was cancelled'),
          use: (asset) async {
            version = asset.version;
            expect(asset.size, size);
            expect(asset.state, HermesMediaAssetState.ready);
            await vault.collectUnused();
            expect(await vault.readVerifiedBytes(version), bytes);
            expect(await db.select(db.hermesMediaAssets).get(), hasLength(1));
          },
        );
        expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
      },
    );
  }

  for (final size in [0, hermesMediaMaximumBytes + 1]) {
    test('invalid byte count $size is refused and diagnosed', () async {
      await expectLater(
        picker.importBytesAndUse(
          bytes: Uint8List(size),
          name: 'message.txt',
          mimeType: 'text/plain',
          kind: HermesMediaKind.document,
          isCurrent: () => true,
          onCancel: () {},
          use: (_) async => fail('Invalid bytes reached the tray'),
        ),
        throwsFormatException,
      );
      final failure = logs.singleWhere(
        (line) => line.contains('event=ui.hermes_attachment.blocked'),
      );
      expect(
        failure,
        contains(size == 0 ? 'reason=empty_file' : 'reason=size_limit'),
      );
      expect(failure, contains('errorRuntimeType=FormatException'));
      expect(
        failure,
        contains(
          size == 0
              ? 'errorCode=attachment_metadata_invalid'
              : 'errorCode=private_file_read_too_large',
        ),
      );
      expect(logs.join(), isNot(contains('message.txt')));
    });
  }
}
