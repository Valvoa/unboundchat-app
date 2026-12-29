// SPDX-License-Identifier: MIT
part of 'sync_service_test.dart';

class _OrderedDownloadErrors implements dio.HttpClientAdapter {
  _OrderedDownloadErrors(this.timeouts);
  final List<bool> timeouts;
  int requests = 0;

  @override
  Future<dio.ResponseBody> fetch(
    dio.RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final timedOut = timeouts[requests++];
    throw dio.DioException(
      requestOptions: options,
      type: timedOut
          ? dio.DioExceptionType.receiveTimeout
          : dio.DioExceptionType.badResponse,
      response: timedOut
          ? null
          : dio.Response(requestOptions: options, statusCode: 500),
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Round3TransferStore
    implements RemoteBlobStore, GenerationRemoteBlobStore {
  _Round3TransferStore(this.uploads, this.downloads);
  final RemoteBlobStore uploads;
  final PresignedS3BlobStore downloads;
  @override
  Future<bool> ensureAvailable() => uploads.ensureAvailable();
  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) => uploads.putObject(key, bytes, contentType: contentType);
  @override
  Future<String> putGenerationObject(
    String key,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) => (uploads as GenerationRemoteBlobStore).putGenerationObject(
    key,
    bytes,
    resetGeneration: resetGeneration,
    contentType: contentType,
  );
  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) =>
      downloads.getObject(key, expectedSize: expectedSize);
  @override
  Future<void> deleteObjects(List<String> keys) => uploads.deleteObjects(keys);
  @override
  Future<List<String>> listObjectKeys({required String prefix}) =>
      uploads.listObjectKeys(prefix: prefix);
  @override
  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(String syncId) =>
      (uploads as GenerationRemoteBlobStore).forgetWorkspaceHistory(syncId);
  @override
  Future<int> getCleanupPendingCount() =>
      (uploads as GenerationRemoteBlobStore).getCleanupPendingCount();
}

Future<Message> _round3AcknowledgedParent(_Sut sut) async {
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
  await (sut.db.update(sut.db.messages)..where((t) => t.id.equals(message.id)))
      .write(const MessagesCompanion(pendingSync: Value(true)));
  await sut.queueManager.enqueueMessage(
    messageId: message.id,
    operation: SyncOperation.create,
  );
  expect((await sut.service.sync()).success, isTrue);
  return sut.db.select(sut.db.messages).getSingle();
}

Future<void> _round3LocalAttachment(
  _Sut sut,
  Directory root,
  int messageId,
  String name,
) async {
  final file = File(p.join(root.path, name));
  await file.writeAsBytes([1, 2, 3]);
  await sut.db
      .into(sut.db.attachments)
      .insert(
        AttachmentsCompanion.insert(
          messageId: messageId,
          filePath: file.path,
          fileName: name,
          type: AttachmentType.document,
          fileSize: 3,
        ),
      );
}

void _registerAttachmentCycleRound3Regressions() {
  for (final realtime in [false, true]) {
    for (final phase in ['uploads', 'downloads', 'upload then download']) {
      for (final timeoutFirst in [false, true]) {
        test(
          'round3 timeout evidence ${timeoutFirst ? "timeout then ordinary" : "ordinary then timeout"} '
          'within $phase through ${realtime ? "realtime" : "normal"} finalization',
          () async {
            final root = await _round2AttachmentRoot();
            final uploadErrors = phase == 'downloads'
                ? <bool>[]
                : phase == 'uploads'
                ? [timeoutFirst, !timeoutFirst]
                : [timeoutFirst];
            final downloadErrors = phase == 'uploads'
                ? <bool>[]
                : phase == 'downloads'
                ? [timeoutFirst, !timeoutFirst]
                : [!timeoutFirst];
            final transport = _OrderedDownloadErrors(downloadErrors);
            final sut = await _buildSut(
              includeAttachments: true,
              attachmentBlobStore: (adapter) {
                // Keep real generation-owned upload storage; replace only the
                // HTTP download transport, below the production wrapper.
                if (downloadErrors.isEmpty) {
                  return adapter.createPresignedS3BlobStore();
                }
                return _Round3TransferStore(
                  adapter.createPresignedS3BlobStore(),
                  PresignedS3BlobStore(
                    supabase: adapter,
                    dio: dio.Dio()..httpClientAdapter = transport,
                    invokeFunction: (action, body) async =>
                        action == 'ensure_available'
                        ? {'available': true}
                        : {'url': 'https://synthetic.invalid/blob'},
                  ),
                );
              },
            );
            addTearDown(() => _teardown(sut));
            final parent = await _round3AcknowledgedParent(sut);
            final previous = sut.service.currentStatus.lastSyncTime;
            final profileTime = (await sut.client
                .readProfile())?['last_sync_at'];
            // Presigned uploads need the fake's signing/commit boundary too.
            // In mixed cases fail metadata after its real fake blob publication.
            for (var i = 0; i < uploadErrors.length; i++) {
              await _round3LocalAttachment(
                sut,
                root,
                parent.id,
                'upload-$i.bin',
              );
            }
            for (var i = 0; i < downloadErrors.length; i++) {
              final metadata = await sut.encryption.encryptAttachmentMetadata(
                fileName: 'synthetic.bin',
                type: 'document',
                fileSize: 3,
              );
              await sut.adapter.from('sync_attachments').upsert({
                'user_id': 'user-abc',
                'sync_id': 'download-$i',
                'message_sync_id': parent.syncId,
                'encrypted_metadata': metadata.encryptedContent,
                'nonce': metadata.nonce,
                'storage_path': 'user-abc/download-$i/file.bin',
                'file_size': 3,
                'is_deleted': false,
                'revision': 1,
              });
            }
            var uploadAttempts = 0;
            sut.adapter.beforeUpsert = (table) async {
              if (table != 'sync_attachments') return;
              final timeout = uploadErrors[uploadAttempts++];
              if (timeout) {
                throw BoundedRemoteTimeout(
                  eventId: 'sync.push.timed_out',
                  budget: const Duration(seconds: 1),
                  cause: TimeoutException('synthetic deadline'),
                );
              }
              throw StateError('synthetic refusal');
            };
            if (realtime) {
              expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
            }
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
            if (realtime) {
              await sut.client.incrementSyncVersion();
              await terminal.future.timeout(const Duration(seconds: 5));
            } else {
              expect((await sut.service.sync()).success, isFalse);
            }
            expect(uploadAttempts, uploadErrors.length);
            expect(transport.requests, downloadErrors.length);
            expect(
              lines,
              contains(
                contains(
                  realtime
                      ? 'event=sync.pull.timed_out'
                      : 'event=sync.cycle.timed_out',
                ),
              ),
              reason: 'any transfer timeout must survive ordinary failures',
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
            expect(
              (await sut.client.readProfile())?['last_sync_at'],
              profileTime,
            );
            expect(
              lines,
              contains(
                allOf(
                  contains('event=sync.attachment_cycle.degraded'),
                  contains('failed=2'),
                ),
              ),
            );
          },
        );
      }
    }
  }
}

void _registerRound3ParentRegressions() {
  test(
    'round3 old acknowledgement outside advanced cursor repairs exhausted edit',
    () async {
      final root = await _round2AttachmentRoot();
      final sut = await _buildSut(includeAttachments: true);
      addTearDown(() => _teardown(sut));
      final parent = await _round3AcknowledgedParent(sut);
      // Persist the pre-upgrade defect, including the terminal update queue.
      await (sut.db.update(
        sut.db.messages,
      )..where((t) => t.id.equals(parent.id))).write(
        MessagesCompanion(
          content: const Value('pending edit'),
          pendingSync: const Value(true),
          syncedAt: const Value(null),
          localRevision: Value(parent.localRevision + 1),
        ),
      );
      await sut.queueManager.enqueueMessage(
        messageId: parent.id,
        syncId: parent.syncId,
        operation: SyncOperation.update,
      );
      await sut.db
          .update(sut.db.syncQueue)
          .write(const SyncQueueCompanion(retryCount: Value(99)));
      await (sut.db.update(
        sut.db.syncState,
      )..where((t) => t.entityType.equals('message'))).write(
        SyncStateCompanion(
          lastSyncAt: Value(DateTime.now().add(const Duration(days: 1))),
        ),
      );
      final queueBefore = await sut.db.select(sut.db.syncQueue).getSingle();
      await _round3LocalAttachment(sut, root, parent.id, 'upgrade.bin');
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      sut.service.setAttachmentSyncEnabled(true);
      await sut.service.sync();
      final repaired = await sut.db.select(sut.db.messages).getSingle();
      expect(
        repaired.syncedAt,
        isNotNull,
        reason: 'old acknowledgement outside cursor must be reconciled',
      );
      expect(repaired.content, 'pending edit');
      expect(repaired.pendingSync, isTrue);
      expect(repaired.localRevision, parent.localRevision + 1);
      expect(await sut.db.select(sut.db.syncQueue).getSingle(), queueBefore);
      expect(
        (await sut.db.select(sut.db.attachments).getSingle()).syncId,
        isNull,
      );
      expect(
        lines,
        contains(
          allOf(
            contains('event=sync.attachment_cycle.ok'),
            contains('held=1'),
            contains('uploaded=0'),
          ),
        ),
      );
      expect(
        lines,
        contains(
          allOf(
            contains('stage=attachment_phase'),
            contains('status=completed'),
            contains('completed=0'),
            contains('total=0'),
          ),
        ),
      );
      await sut.service.sync();
      expect(
        lines,
        contains(
          allOf(
            contains('stage=attachment_phase'),
            contains('status=completed'),
            contains('completed=1'),
            contains('total=1'),
          ),
        ),
      );
      expect(await sut.db.select(sut.db.syncQueue).getSingle(), queueBefore);
      expect(
        lines,
        contains(
          allOf(
            contains('step=held_parent_reconcile_completed'),
            contains('completed=1'),
          ),
        ),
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
    },
  );

  test(
    'round3 absent parents remain held with bounded lookups and backoff',
    () async {
      final root = await _round2AttachmentRoot();
      var clock = DateTime.now();
      final sut = await _buildSut(includeAttachments: true, now: () => clock);
      addTearDown(() => _teardown(sut));
      final parent = await _round3AcknowledgedParent(sut);
      sut.adapter.beforeUpsert = (table) async {
        if (table == 'sync_messages') throw StateError('create refused');
      };
      final probedIds = <Set<String>>[];
      sut.adapter.onSelectQuery = (table, columns, syncIds, limit) {
        if (table != 'sync_messages' || !columns.contains('user_id,')) return;
        expect(syncIds, isNotNull);
        expect(
          syncIds!.length,
          lessThanOrEqualTo(AttachmentSyncService.heldParentProbeLimit),
        );
        expect(limit, AttachmentSyncService.heldParentProbeLimit);
        probedIds.add(syncIds);
      };
      const count = AttachmentSyncService.heldParentProbeLimit + 3;
      for (var i = 0; i < count; i++) {
        final message = await insertTestMessage(
          sut.db,
          conversationId: parent.conversationId,
          syncId: 'absent-$i',
        );
        await (sut.db.update(sut.db.messages)
              ..where((t) => t.id.equals(message.id)))
            .write(const MessagesCompanion(pendingSync: Value(true)));
        await _round3LocalAttachment(sut, root, message.id, 'absent-$i.bin');
      }
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      sut.service.setAttachmentSyncEnabled(true);
      await sut.service.sync();
      final probes = lines
          .where((line) => line.contains('step=held_parent_reconcile_started'))
          .toList();
      expect(
        probes,
        hasLength(1),
        reason: 'held parent lookup must run outside the pull cursor',
      );
      expect(
        probedIds.single,
        hasLength(AttachmentSyncService.heldParentProbeLimit),
      );
      expect(
        probes.single,
        contains('count=${AttachmentSyncService.heldParentProbeLimit}'),
      );
      expect(
        lines,
        contains(
          allOf(
            contains('event=sync.attachment_cycle.ok'),
            contains('held=$count'),
            contains('uploaded=0'),
          ),
        ),
      );
      lines.clear();
      await sut.service.sync();
      expect(
        lines.where(
          (line) => line.contains('step=held_parent_reconcile_started'),
        ),
        isEmpty,
        reason: 'backoff must prevent repeated probes',
      );
      expect(probedIds, hasLength(1));
      clock = clock.add(AttachmentSyncService.heldParentProbeBackoff);
      lines.clear();
      await sut.service.sync();
      expect(
        lines,
        contains(
          allOf(
            contains('step=held_parent_reconcile_started'),
            contains('count=3'),
          ),
        ),
        reason: 'bounded rotation must reach later held parents',
      );
      expect(probedIds, hasLength(2));
      expect(probedIds.last, hasLength(3));
      expect(probedIds.first.intersection(probedIds.last), isEmpty);
      expect(
        (await sut.db.select(sut.db.attachments).get()).every(
          (a) => a.syncId == null,
        ),
        isTrue,
      );
      final held = (await sut.db.select(sut.db.messages).get()).where(
        (m) => m.syncId!.startsWith('absent-'),
      );
      expect(held.every((m) => m.syncedAt == null && m.pendingSync), isTrue);
    },
  );

  for (final identity in [
    'owner',
    'conversation',
    'message',
    'deleted',
    'local change',
  ]) {
    test(
      'round3 reconciliation refuses mismatched $identity identity',
      () async {
        final root = await _round2AttachmentRoot();
        final sut = await _buildSut(includeAttachments: true);
        addTearDown(() => _teardown(sut));
        final parent = await _round3AcknowledgedParent(sut);
        await (sut.db.update(
          sut.db.messages,
        )..where((t) => t.id.equals(parent.id))).write(
          const MessagesCompanion(
            pendingSync: Value(true),
            syncedAt: Value(null),
          ),
        );
        await (sut.db.update(
          sut.db.syncState,
        )..where((t) => t.entityType.equals('message'))).write(
          SyncStateCompanion(
            lastSyncAt: Value(DateTime.now().add(const Duration(days: 1))),
          ),
        );
        await _round3LocalAttachment(sut, root, parent.id, 'identity.bin');
        sut.adapter.selectProjectionTransform = (table, row) {
          if (table != 'sync_messages') return row;
          return {
            ...row,
            if (identity == 'owner') 'user_id': 'other',
            if (identity == 'conversation') 'conversation_sync_id': 'other',
            if (identity == 'message') 'sync_id': 'other',
            if (identity == 'deleted') 'is_deleted': true,
          };
        };
        if (identity == 'local change') {
          var reconciling = false;
          AppLogger.instance.installSessionSink((line) {
            if (line.contains('step=held_parent_reconcile_started')) {
              reconciling = true;
            }
          });
          addTearDown(AppLogger.instance.clearSessionSink);
          sut.adapter.beforeSelect = (table) async {
            if (table == 'sync_messages' && reconciling) {
              await (sut.db.update(sut.db.messages)
                    ..where((t) => t.id.equals(parent.id)))
                  .write(const MessagesCompanion(syncId: Value('changed')));
            }
          };
        }
        sut.service.setAttachmentSyncEnabled(true);
        await sut.service.sync();
        expect(
          (await sut.db.select(sut.db.messages).getSingle()).syncedAt,
          isNull,
        );
        expect(
          (await sut.db.select(sut.db.attachments).getSingle()).syncId,
          isNull,
        );
      },
    );
  }
}
