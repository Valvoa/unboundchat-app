// SPDX-License-Identifier: MIT
part of 'attachment_sync_service_test.dart';

void _registerAttachmentCycleRegressions() {
  for (final scenario in [
    'held attachments are not marked completed',
    'holds are not counted with uploads not admitted',
    'holds survive download phase failure',
    'orphan maintenance runs while holds remain',
    'early upload holds then uploads after ack',
  ]) {
    test(scenario, () async {
      var entitled = true;
      final sut = await _buildSut(canUpload: () => entitled);
      addTearDown(() => _tearDownSut(sut));
      final conversation = await insertTestConversation(
        sut.db,
        syncId: 'conv-1',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conv-1')],
      );
      final message = await insertTestMessage(
        sut.db,
        conversationId: conversation.id,
        syncId: 'msg-1',
      );
      await (sut.db.update(sut.db.messages)
            ..where((t) => t.id.equals(message.id)))
          .write(const MessagesCompanion(pendingSync: Value(true)));
      final path = p.join(sut.attachmentsDir.path, 'pending.bin');
      await _writeLocalFile(path, [1, 2, 3]);
      await sut.db
          .into(sut.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: path,
              fileName: 'pending.bin',
              type: AttachmentType.document,
              fileSize: 3,
            ),
          );
      final battery = _DiagnosticBattery();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      final progress = _DiagnosticProgress();
      when(() => progress.pendingAttachments).thenReturn(1);
      when(
        () => progress.startAttachmentPhase(
          allowUploads: any(named: 'allowUploads'),
        ),
      ).thenAnswer((_) async {});
      final realtime = _DiagnosticRealtime();
      when(() => realtime.incrementVersion()).thenAnswer((_) async {});
      final orchestrator = AttachmentSyncOrchestrator(
        db: sut.db,
        supabase: sut.adapter,
        auth: sut.auth,
        encryption: sut.encryption,
        batteryService: battery,
        realtime: realtime,
        pull: _DiagnosticPull(),
        attachmentSyncService: sut.service,
      )..setEnabled(true);
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final allowUploads =
          scenario != 'holds are not counted with uploads not admitted';
      if (scenario == 'holds survive download phase failure') {
        sut.adapter.beforeSelect = (table) async {
          if (table == 'sync_attachments') {
            throw StateError('inventory refused');
          }
        };
      }
      final result = await orchestrator.runForFullSync(
        pulledItems: 0,
        progress: progress,
        allowWrites: allowUploads,
      );
      expect(result.heldCount, allowUploads ? 1 : 0);
      expect(result.doneCount, 0);
      verifyNever(() => progress.advanceAttachment());
      expect(
        (await sut.db.select(sut.db.attachments).getSingle()).syncId,
        isNull,
      );
      if (scenario == 'holds survive download phase failure') {
        expect(result.state, AttachmentCycleState.failed);
        expect(result.downloadPhaseCompleted, isFalse);
        expect(
          capture.lines,
          contains(contains('event=sync.attachment_cycle.degraded')),
        );
        return;
      }
      expect(result.failedCount, 0);
      expect(result.downloadPhaseCompleted, isTrue);
      expect(
        await sut.service.getPendingAttachmentTransferCount(
          includeUploads: true,
        ),
        0,
      );
      if (scenario == 'held attachments are not marked completed') {
        expect(
          capture.lines,
          contains(
            allOf(
              contains('stage=attachment_phase'),
              contains('status=completed'),
              contains('completed=0'),
            ),
          ),
        );
        expect(capture.lines, contains(contains('held=1')));
      }
      if (scenario == 'holds are not counted with uploads not admitted') {
        entitled = false;
        final locked = await orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
        );
        expect(locked.heldCount, 0);
        expect(locked.doneCount, 0);
        entitled = true;
        sut.service.setWiping(true);
        final wiping = await orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
        );
        expect(wiping.heldCount, 0);
        expect(wiping.doneCount, 0);
      }
      if (scenario == 'orphan maintenance runs while holds remain') {
        expect(
          capture.lines,
          contains(
            allOf(
              contains('event=sync.attachment_orphan_cleanup.'),
              contains('phase=started'),
            ),
          ),
        );
        expect(await sut.service.findOrphanedAttachments(), isEmpty);
        expect(await File(path).exists(), isTrue);
      }
      if (scenario == 'early upload holds then uploads after ack') {
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [buildEncryptedRow(syncId: 'msg-1', parentSyncId: 'conv-1')],
        );
        await (sut.db.update(sut.db.messages)
              ..where((t) => t.id.equals(message.id)))
            .write(MessagesCompanion(syncedAt: Value(DateTime.now())));
        final next = await orchestrator.runForFullSync(
          pulledItems: 0,
          progress: progress,
        );
        expect(next.state, AttachmentCycleState.done);
        expect(next.heldCount, 0);
        expect(next.doneCount, 1);
        verify(() => progress.advanceAttachment()).called(1);
      }
    });
  }
}
