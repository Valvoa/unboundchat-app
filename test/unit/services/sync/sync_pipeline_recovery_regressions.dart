// SPDX-License-Identifier: MIT
part of 'sync_service_test.dart';

class _MockSettingsOrchestrator extends Mock
    implements SettingsSyncOrchestrator {}

void _registerSyncPipelineRecoveryRegressions() {
  test(
    'parent recovery releases the full-sync lock for partition switching',
    () async {
      final attachment = _MockAttachmentSyncService();
      when(() => attachment.releasedDownloadHolds).thenReturn(0);
      when(
        () => attachment.getPendingAttachmentCount(),
      ).thenAnswer((_) async => 1);
      when(
        () => attachment.getPendingAttachmentTransferCount(
          includeUploads: any(named: 'includeUploads'),
        ),
      ).thenAnswer((_) async => 1);
      final sut = await _buildSut(
        attachmentOverride: attachment,
        timeouts: const SyncTimeouts(read: Duration(milliseconds: 30)),
      );
      addTearDown(() => _teardown(sut));
      final recover =
          verify(
                () => attachment.onFetchMissingMessages = captureAny(),
              ).captured.single
              as Future<void> Function(Set<String>);
      var recovering = false;
      final entered = Completer<void>();
      final stalled = Completer<void>();
      sut.adapter.beforeSelect = (table) async {
        if (recovering && table == 'sync_messages') {
          entered.complete();
          await stalled.future;
        }
      };
      when(
        () => attachment.syncAttachments(
          onProgress: any(named: 'onProgress'),
          allowUploads: any(named: 'allowUploads'),
          runId: any(named: 'runId'),
        ),
      ).thenAnswer((_) async {
        recovering = true;
        await recover({'older-message'});
        return AttachmentSyncResult.success();
      });
      sut.service.setAttachmentSyncEnabled(true);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final sync = sut.service.sync();
      try {
        await entered.future.timeout(const Duration(seconds: 3));
        await sut.service.beginLocalDataPartitionSwitch().timeout(
          const Duration(seconds: 1),
        );
        final result = await sync;
        expect(result.success, isFalse);
        expect(result.cause, isA<BoundedRemoteTimeout>());
        expect(sut.service.isSyncing, isFalse);
        expect(
          lines.any((line) => line.contains('event=sync.cycle.timed_out')),
          isTrue,
        );
      } finally {
        stalled.complete();
        await sync;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await sut.db.select(sut.db.messages).get(), isEmpty);
    },
  );

  for (final byId in [false, true]) {
    test('persona recovery preserves first-sync link; byId=$byId', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final encrypted = await sut.encryption.encryptConversation(
        buildTestConversation(title: 'Linked conversation'),
        context: SyncCiphertextContext(
          ownerUserId: 'user-abc',
          recordType: 'sync_conversations',
          recordId: 'linked-conversation',
          revision: 1,
        ),
        systemPromptName: 'Custom',
        systemPromptSyncId: byId ? 'custom-persona' : null,
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'linked-conversation',
            encryptedContent: encrypted.encryptedContent,
            nonce: encrypted.nonce,
          ),
        ],
      );
      final settings = _MockSettingsOrchestrator();
      when(() => settings.syncAllSettings()).thenAnswer((_) async {
        await SystemPromptRepository(sut.db).importPromptsDocument({
          'v': 2,
          'prompts': [
            {
              'syncId': 'custom-persona',
              'name': 'Custom',
              'content': 'Private instructions',
              'updatedAt': '2026-01-01T00:00:00Z',
              'localRevision': 1,
            },
          ],
        });
        return SettingsSyncResult.success(pulled: 1);
      });
      sut.service.setOnSyncComplete(
        () => syncSettingsForCycle(settings, allowWrites: true),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final first = await sut.service.sync();
      expect(first.remainingWork.deferredDependencies, 1);
      expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      // Reconstructing the cycle must recover the original row without a new
      // server edit: a cursor beyond it would strand the relationship forever.
      final result = await sut.service.sync();
      expect(result.success, isTrue, reason: result.error);
      final conversation = await sut.db
          .select(sut.db.conversations)
          .getSingle();
      final persona = await (sut.db.select(
        sut.db.systemPrompts,
      )..where((row) => row.syncId.equals('custom-persona'))).getSingle();
      expect(conversation.systemPromptId, persona.id);
      expect(conversation.pendingSync, isFalse);
      expect(conversation.localRevision, 1);
      expect(
        lines.any((line) => line.contains('step=deferred_parent')),
        isTrue,
      );
      expect(lines.join(), isNot(contains('Private instructions')));
      expect(await sut.queueManager.getPendingCount(), 0);
    });
  }

  for (final allowWrites in [false, true]) {
    for (final apiResult in [
      null,
      ApiKeyPushResult.failed,
      ApiKeyPushResult.unknown,
      ApiKeyPushResult.conflict,
      ApiKeyPushResult.blocked,
    ]) {
      test('settings recovery reports partial full sync; '
          'writes=$allowWrites keys=$apiResult', () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'settings-independent',
          title: 'Committed',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        final settings = _MockSettingsOrchestrator();
        var succeeds = false;
        Future<SettingsSyncResult> outcome() async => succeeds
            ? SettingsSyncResult.success()
            : apiResult == null
            ? SettingsSyncResult.failure('PRIVATE_settings_upload')
            : SettingsSyncResult.withApiKeys(
                outcome: apiResult,
                blockedReason: apiResult == ApiKeyPushResult.blocked
                    ? 'no_encryption_key'
                    : null,
              );
        when(() => settings.syncAllSettings()).thenAnswer((_) => outcome());
        when(() => settings.pullAllSettings()).thenAnswer((_) => outcome());
        sut.service.setOnSyncComplete(
          () => syncSettingsForCycle(settings, allowWrites: allowWrites),
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final result = await sut.service.sync();
        expect(result.isDegraded, isTrue);
        expect(
          result.quarantined.any((row) => row.entityType == 'settings'),
          isTrue,
        );
        final quarantineLines = lines
            .where((line) => line.contains('kind=quarantine_entry'))
            .toList();
        expect(quarantineLines, hasLength(1));
        expect(quarantineLines.single, contains('entityType=settings'));
        expect(
          quarantineLines.single,
          contains(
            apiResult == ApiKeyPushResult.unknown
                ? 'step=settings_unknown'
                : 'step=settings_retry',
          ),
        );
        expect(quarantineLines.single, contains('errorCode='));
        expect(quarantineLines.single, isNot(contains('Ref=')));
        if (apiResult == ApiKeyPushResult.blocked) {
          final callback = lines.singleWhere(
            (line) => line.contains('event=sync.post_sync_callback.degraded'),
          );
          expect(callback, contains('apiKeyBlockedReason=no_encryption_key'));
          expect(callback, contains('reason=sync_settings_state_invalid'));
        }
        expect(result.pulledCount, 1);
        expect(
          (await sut.db.select(sut.db.conversations).getSingle()).title,
          'Committed',
        );
        final cursor = await CursorManager(sut.db).getLastSync('conversation');
        expect(cursor, isNotNull);
        expect(
          sut.service.currentStatus.reason,
          SyncStatusReason.quarantinedItems,
        );
        expect(sut.service.currentStatus.lastSyncTime, isNull);
        expect((await sut.client.readProfile())?['last_sync_at'], isNull);
        expect(sut.healthMonitor.getSnapshot().lastSuccessfulSync, isNull);
        expect(
          lines.any(
            (line) => line.contains('event=sync.post_sync_callback.degraded'),
          ),
          isTrue,
        );
        expect(
          lines.any((line) => line.contains('event=sync.cycle.degraded')),
          isTrue,
        );
        expect(lines.join(), isNot(contains('PRIVATE_settings_upload')));
        if (apiResult == ApiKeyPushResult.unknown) {
          expect(
            lines.any((line) => line.contains('retryState=outcome_unknown')),
            isTrue,
          );
        }

        succeeds = true;
        final retried = await sut.service.sync();
        expect(retried.success, isTrue);
        expect(retried.isDegraded, isFalse);
        expect(sut.service.currentStatus.reason, SyncStatusReason.complete);
        expect(await CursorManager(sut.db).getLastSync('conversation'), cursor);
        expect((await sut.db.select(sut.db.conversations).get()).length, 1);
        expect(sut.healthMonitor.getSnapshot().lastSuccessfulSync, isNotNull);
      });
    }
  }
}
