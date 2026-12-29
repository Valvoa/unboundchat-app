// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/services/chat/generated_image_attachment_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/tools/public_image_loader.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

const _onePixelPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
    'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';

List<int> get _onePixelPng => base64Decode(_onePixelPngBase64);

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final dir = Directory(p.join(root, name));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir.path;
  }

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('generated_image_test_');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
  });

  tearDown(() {
    AppDirectories.clearCache();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  GeneratedImageAttachmentService buildService(
    db, {
    Future<void> Function(int messageId)? beforeMigrationCas,
    PublicImageLoader? imageLoader,
  }) {
    return GeneratedImageAttachmentService(
      db: db,
      attachmentRepository: AttachmentRepository(db),
      syncQueueManager: SyncQueueManager(db),
      beforeMigrationCas: beforeMigrationCas,
      imageLoader: imageLoader,
    );
  }

  test(
    'saveGeneratedImages creates local image attachment from data URL',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
      );

      final service = buildService(db);
      const dataUrl = 'data:image/png;base64,$_onePixelPngBase64';

      final result = await service.saveGeneratedImages(
        messageId: message.id,
        imageUrls: [dataUrl],
      );

      expect(result.savedCount, 1);
      expect(result.failedUrls, isEmpty);

      final attachments = await db.select(db.attachments).get();
      expect(attachments, hasLength(1));
      expect(attachments.single.messageId, message.id);
      expect(attachments.single.type, AttachmentType.image);
      expect(attachments.single.mimeType, 'image/png');
      expect(File(attachments.single.filePath).readAsBytesSync(), _onePixelPng);
    },
  );

  test('mixed migration preserves only failed image occurrences', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    const good = 'data:image/png;base64,$_onePixelPngBase64';
    const bad = 'data:image/png;base64,AAAA';
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      content: '![good]($good)\n![bad]($bad)',
    );
    expect(await buildService(db).migrateEmbeddedGeneratedImages(), 1);
    final row = await (db.select(
      db.messages,
    )..where((t) => t.id.equals(message.id))).getSingle();
    expect(row.content, '![bad]($bad)');
    expect(
      lines.any(
        (line) =>
            line.contains('chat.generated_image_externalize.degraded') &&
            line.contains('errorCode='),
      ),
      isTrue,
    );
    expect(await db.select(db.attachments).get(), hasLength(1));
  });

  test('repeated URL preserves the occurrence whose save failed', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    const url = 'data:image/png;base64,$_onePixelPngBase64';
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      content: '![first]($url)\n![second]($url)',
    );
    final service = buildService(db, imageLoader: _SecondLoadFails());
    expect(await service.migrateEmbeddedGeneratedImages(), 1);
    final row = await (db.select(
      db.messages,
    )..where((t) => t.id.equals(message.id))).getSingle();
    expect(row.content, '![second]($url)');
  });

  test(
    'deletion while loading an image cannot publish an attachment',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final service = buildService(
        db,
        imageLoader: _DeletingLoader(() async {
          await (db.update(db.messages)..where((t) => t.id.equals(message.id)))
              .write(const MessagesCompanion(isDeleted: Value(true)));
        }),
      );
      final result = await service.saveGeneratedImages(
        messageId: message.id,
        imageUrls: ['data:image/png;base64,$_onePixelPngBase64'],
      );
      expect(result.savedCount, 0);
      expect(await db.select(db.attachments).get(), isEmpty);
      final directory = await AppDirectories.getAttachmentsDirectory(
        identity: db.localDataIdentity,
      );
      expect(directory.listSync(), isEmpty);
      expect(
        lines.any(
          (line) =>
              line.contains('chat.generated_image_externalize.degraded') &&
              line.contains('errorCode='),
        ),
        isTrue,
      );
    },
  );

  test('CAS rollback retains verified preexisting file', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    const url = 'data:image/png;base64,$_onePixelPngBase64';
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      content: url,
    );
    final directory = await AppDirectories.getAttachmentsDirectory(
      identity: db.localDataIdentity,
    );
    final digest = sha256.convert(_onePixelPng).toString().substring(0, 12);
    final file = File(
      p.join(directory.path, '${message.id}-generated-image-1-$digest.png'),
    );
    await file.writeAsBytes(_onePixelPng);
    final service = buildService(
      db,
      beforeMigrationCas: (id) async {
        await (db.update(db.messages)..where((t) => t.id.equals(id))).write(
          MessagesCompanion(localRevision: Value(message.localRevision + 1)),
        );
      },
    );
    expect(await service.migrateEmbeddedGeneratedImages(), 0);
    expect(await db.select(db.attachments).get(), isEmpty);
    expect(await file.readAsBytes(), _onePixelPng);
  });

  for (final sameLength in [false, true]) {
    test(
      'migration repairs ${sameLength ? "corrupt" : "truncated"} destination',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final db = createTestDatabase();
        addTearDown(db.close);
        final conversation = await insertTestConversation(db);
        const dataUrl = 'data:image/png;base64,$_onePixelPngBase64';
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          role: MessageRole.assistant,
          content: dataUrl,
        );
        final directory = await AppDirectories.getAttachmentsDirectory(
          identity: db.localDataIdentity,
        );
        final digest = sha256.convert(_onePixelPng).toString().substring(0, 12);
        final file = File(
          p.join(directory.path, '${message.id}-generated-image-1-$digest.png'),
        );
        await file.writeAsBytes(
          List.filled(sameLength ? _onePixelPng.length : 4, 0),
        );
        expect(await buildService(db).migrateEmbeddedGeneratedImages(), 1);
        expect(await file.readAsBytes(), _onePixelPng);
        expect(
          lines.any(
            (line) =>
                line.contains('existing_file_repair') &&
                line.contains('errorCode=attachment_copy_integrity_mismatch'),
          ),
          isTrue,
        );
      },
    );
  }

  test('generated remote image cannot reach a private address', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
    );
    final transport = _NoRequestTransport();
    final service = buildService(
      db,
      imageLoader: PublicImageLoader(transport: transport),
    );

    final result = await service.saveGeneratedImages(
      messageId: message.id,
      imageUrls: const ['http://127.0.0.1/private.png'],
    );

    expect(result.savedCount, 0);
    expect(result.failedUrls, ['http://127.0.0.1/private.png']);
    expect(transport.requestCount, 0);
    expect(await db.select(db.attachments).get(), isEmpty);
  });

  test(
    'migrateEmbeddedGeneratedImages strips base64 and queues message update',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      const dataUrl = 'data:image/png;base64,$_onePixelPngBase64';
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        syncId: 'msg-sync-1',
        content: 'Here it is\n\n![Generated Image]($dataUrl)',
      );

      final service = buildService(db);
      final migrated = await service.migrateEmbeddedGeneratedImages();

      expect(migrated, 1);

      final updated = await (db.select(
        db.messages,
      )..where((t) => t.id.equals(message.id))).getSingle();
      expect(updated.content, 'Here it is');
      expect(updated.pendingSync, isTrue);
      expect(updated.localRevision, message.localRevision + 1);

      final attachments = await db.select(db.attachments).get();
      expect(attachments, hasLength(1));
      expect(File(attachments.single.filePath).readAsBytesSync(), _onePixelPng);

      final queue = await db.select(db.syncQueue).get();
      expect(queue, hasLength(1));
      expect(queue.single.entityType, 'message');
      expect(queue.single.entityId, message.id);
      expect(queue.single.operation, SyncOperation.update);
    },
  );
  test(
    'migration CAS failure rolls back attachments from that attempt',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      const dataUrl = 'data:image/png;base64,$_onePixelPngBase64';
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        content: 'Inline\n\n![Generated Image]($dataUrl)',
      );
      final service = buildService(
        db,
        beforeMigrationCas: (messageId) async {
          await (db.update(
            db.messages,
          )..where((t) => t.id.equals(messageId))).write(
            MessagesCompanion(
              content: const Value('Concurrent edit $dataUrl'),
              localRevision: Value(message.localRevision + 1),
            ),
          );
        },
      );

      final migrated = await service.migrateEmbeddedGeneratedImages();

      expect(migrated, 0);
      final current = await (db.select(
        db.messages,
      )..where((t) => t.id.equals(message.id))).getSingle();
      expect(current.content, contains(dataUrl));
      expect(await db.select(db.attachments).get(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final directory = await AppDirectories.getAttachmentsDirectory(
        identity: db.localDataIdentity,
      );
      expect(directory.listSync(), isEmpty);
    },
  );
}

class _NoRequestTransport extends PublicUrlFetchTransport {
  var requestCount = 0;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) {
    requestCount += 1;
    throw StateError('A private image URL reached the transport.');
  }
}

class _SecondLoadFails extends PublicImageLoader {
  int calls = 0;
  @override
  Future<PublicImageData> load(
    String source, {
    Uint8List? cachedBytes,
    PublicImageLoadCancellation? cancellation,
  }) async {
    if (++calls == 2) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidImageBody,
      );
    }
    return PublicImageData(
      bytes: Uint8List.fromList(_onePixelPng),
      mimeType: 'image/png',
    );
  }
}

class _DeletingLoader extends PublicImageLoader {
  _DeletingLoader(this.onLoad);
  final Future<void> Function() onLoad;
  @override
  Future<PublicImageData> load(
    String source, {
    Uint8List? cachedBytes,
    PublicImageLoadCancellation? cancellation,
  }) async {
    await onLoad();
    return PublicImageData(
      bytes: Uint8List.fromList(_onePixelPng),
      mimeType: 'image/png',
    );
  }
}
