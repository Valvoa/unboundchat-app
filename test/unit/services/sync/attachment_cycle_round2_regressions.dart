// SPDX-License-Identifier: MIT
part of 'sync_service_test.dart';

/// A transport deadline, below the real presigned store and download batch.
class _DeadlineHttpAdapter implements dio.HttpClientAdapter {
  int requests = 0;

  @override
  Future<dio.ResponseBody> fetch(
    dio.RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    throw dio.DioException(
      requestOptions: options,
      type: dio.DioExceptionType.receiveTimeout,
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<Directory> _round2AttachmentRoot() async {
  final root = await Directory.systemTemp.createTemp('attachment-round2-');
  final original = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _DependencyPaths(root);
  AppDirectories.clearCache();
  addTearDown(() async {
    PathProviderPlatform.instance = original;
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  });
  return root;
}

void _registerAttachmentCycleRound2Regressions() {
  for (final lostAck in [false, true]) {
    test('acknowledged parents do not remain held after edit in flight '
        'lostAck=$lostAck', () async {
      final root = await _round2AttachmentRoot();
      final sut = await _buildSut(includeAttachments: true);
      addTearDown(() => _teardown(sut));
      final conversation = await insertTestConversation(sut.db);
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conversation.id,
        operation: SyncOperation.create,
      );
      expect((await sut.service.pushOnly()).success, isTrue);
      final message = await insertTestMessage(
        sut.db,
        conversationId: conversation.id,
      );
      await (sut.db.update(sut.db.messages)
            ..where((t) => t.id.equals(message.id)))
          .write(const MessagesCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueMessage(
        messageId: message.id,
        operation: SyncOperation.create,
      );
      final file = File(p.join(root.path, 'pending.bin'));
      await file.writeAsBytes([1, 2, 3]);
      await sut.db
          .into(sut.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: file.path,
              fileName: 'pending.bin',
              type: AttachmentType.document,
              fileSize: 3,
            ),
          );
      var edited = false;
      sut.adapter.afterUpsert = (table) async {
        if (table != 'sync_messages' || edited) return;
        edited = true;
        final current = await sut.db.select(sut.db.messages).getSingle();
        await (sut.db.update(
          sut.db.messages,
        )..where((t) => t.id.equals(message.id))).write(
          MessagesCompanion(
            content: const Value('pending edit'),
            localRevision: Value(current.localRevision + 1),
          ),
        );
        await sut.queueManager.enqueueMessage(
          messageId: message.id,
          syncId: current.syncId,
          operation: SyncOperation.update,
        );
        if (lostAck) throw TimeoutException('lost create response');
      };
      await sut.service.pushOnly();
      sut.adapter.afterUpsert = null;
      expect(edited, isTrue);
      sut.adapter.beforeUpsert = (table) async {
        if (table == 'sync_messages') throw StateError('edit rejected');
      };
      if (lostAck) {
        expect(
          (await sut.db.select(sut.db.messages).getSingle()).syncedAt,
          isNull,
        );
        // A full pull recognizes the committed create without pushing its edit.
        await sut.service.sync();
      }
      final acknowledged = await sut.db.select(sut.db.messages).getSingle();
      expect(acknowledged.pendingSync, isTrue);
      expect(acknowledged.content, 'pending edit');
      expect(
        acknowledged.syncedAt,
        isNotNull,
        reason: 'first acknowledgement must survive a superseded snapshot',
      );
      // Even a permanently failed edit cannot revoke first-write evidence.
      await sut.db
          .update(sut.db.syncQueue)
          .write(const SyncQueueCompanion(retryCount: Value(99)));
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      sut.service.setAttachmentSyncEnabled(true);
      await sut.service.sync();
      expect(
        (await sut.db.select(sut.db.attachments).getSingle()).syncId,
        isNotNull,
      );
      expect(
        lines,
        contains(
          allOf(
            contains('event=sync.attachment_cycle.'),
            contains('uploaded=1'),
          ),
        ),
      );
      expect(
        (await sut.db.select(sut.db.messages).getSingle()).content,
        'pending edit',
      );
      expect(
        (await sut.db.select(sut.db.messages).getSingle()).pendingSync,
        isTrue,
      );
    });
  }

  for (final realtime in [false, true]) {
    test('item timeouts retain terminal classification through '
        '${realtime ? "realtime" : "normal"} finalization', () async {
      await _round2AttachmentRoot();
      final transport = _DeadlineHttpAdapter();
      final sut = await _buildSut(
        includeAttachments: true,
        attachmentBlobStore: (adapter) => PresignedS3BlobStore(
          supabase: adapter,
          dio: dio.Dio()..httpClientAdapter = transport,
          invokeFunction: (action, body) async => {
            'url': 'https://synthetic.invalid/download',
          },
        ),
      );
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      final conversation = await insertTestConversation(sut.db);
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conversation.id,
        operation: SyncOperation.create,
      );
      final message = await insertTestMessage(
        sut.db,
        conversationId: conversation.id,
      );
      await (sut.db.update(sut.db.messages)
            ..where((t) => t.id.equals(message.id)))
          .write(const MessagesCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueMessage(
        messageId: message.id,
        operation: SyncOperation.create,
      );
      expect((await sut.service.sync()).success, isTrue);
      final parent = await sut.db.select(sut.db.messages).getSingle();
      final previous = sut.service.currentStatus.lastSyncTime;
      final profileTime = (await sut.client.readProfile())?['last_sync_at'];
      if (realtime) {
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
      }
      final metadata = await sut.encryption.encryptAttachmentMetadata(
        fileName: 'synthetic.bin',
        type: 'document',
        fileSize: 3,
      );
      final lines = <String>[];
      final terminal = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        lines.add(line);
        if (line.contains('trigger=realtime') &&
            (line.contains('event=sync.pull.timed_out') ||
                line.contains('event=sync.pull.failed') ||
                line.contains('event=sync.pull.ok')) &&
            !terminal.isCompleted) {
          terminal.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      sut.service.setAttachmentSyncEnabled(true);
      await sut.adapter.from('sync_attachments').upsert({
        'user_id': 'user-abc',
        'sync_id': 'timeout-attachment',
        'message_sync_id': parent.syncId,
        'encrypted_metadata': metadata.encryptedContent,
        'nonce': metadata.nonce,
        'storage_path': 'user-abc/timeout-attachment/file.bin',
        'file_size': 3,
        'is_deleted': false,
        'revision': 1,
      });
      if (realtime) {
        await sut.client.incrementSyncVersion();
        await terminal.future.timeout(const Duration(seconds: 5));
      } else {
        expect((await sut.service.sync()).success, isFalse);
      }
      expect(transport.requests, 1);
      expect(
        lines,
        contains(contains('event=sync.attachment_download.timed_out')),
      );
      expect(
        lines,
        contains(
          contains(
            realtime
                ? 'event=sync.pull.timed_out'
                : 'event=sync.cycle.timed_out',
          ),
        ),
      );
      expect(
        lines.where(
          (line) =>
              line.contains('event=sync.pull.ok') ||
              line.contains('event=sync.cycle.ok'),
        ),
        isEmpty,
      );
      expect(sut.service.currentStatus.lastSyncTime, previous);
      expect((await sut.client.readProfile())?['last_sync_at'], profileTime);
    });
  }
}
