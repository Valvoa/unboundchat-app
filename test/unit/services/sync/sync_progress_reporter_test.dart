// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_progress_reporter.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart'
    show SyncState, SyncStatus;

class _MockSyncQueueManager extends Mock implements SyncQueueManager {}

class _MockCursorManager extends Mock implements CursorManager {}

class _MockPullPipeline extends Mock implements PullPipeline {}

class _MockAttachmentSyncService extends Mock
    implements AttachmentSyncService {}

class _RecordingSyncStateMachine implements SyncStateMachine {
  SyncStatus _currentStatus = SyncStatus(state: SyncState.idle);
  bool _isSyncing = false;
  bool _isWiping = false;

  @override
  SyncStatus get currentStatus => _currentStatus;

  @override
  bool get isSyncing => _isSyncing;

  @override
  bool get isWiping => _isWiping;

  @override
  Stream<SyncStatus> get statusStream => const Stream.empty();

  @override
  Stream<bool> get activityStream => const Stream.empty();

  @override
  void acquireLock() {
    _isSyncing = true;
  }

  @override
  void clearCancelledCycleProgress() {
    final previous = _currentStatus;
    setStatus(
      SyncStatus(
        state: SyncState.idle,
        lastSyncTime: previous.lastSyncTime,
        pendingChanges: previous.pendingChanges,
        remainingWork: previous.remainingWork,
        repairRequiredCount: previous.repairRequiredCount,
      ),
    );
  }

  @override
  void dispose() {}

  @override
  void releaseLock() {
    _isSyncing = false;
  }

  @override
  void setStatus(SyncStatus status) {
    _currentStatus = status;
  }

  @override
  void setWiping(bool wiping) {
    _isWiping = wiping;
  }

  @override
  Future<void> waitUntilIdle() => Future<void>.value();
}

void main() {
  late _MockSyncQueueManager queueManager;
  late _MockCursorManager cursors;
  late _MockPullPipeline pull;
  late _MockAttachmentSyncService attachments;
  late _RecordingSyncStateMachine state;

  setUp(() {
    queueManager = _MockSyncQueueManager();
    cursors = _MockCursorManager();
    pull = _MockPullPipeline();
    attachments = _MockAttachmentSyncService();
    state = _RecordingSyncStateMachine();

    when(() => queueManager.getPendingCount()).thenAnswer((_) async => 0);
    when(() => cursors.getLastSync(any())).thenAnswer((_) async => null);
    when(
      () => pull.getRemoteItemCounts(
        null,
        null,
        null,
        null,
        costEventSince: null,
        agentMemorySince: null,
        agentRunSince: null,
      ),
    ).thenAnswer((_) async => const {});
  });

  SyncProgressReporter createReporter() {
    return SyncProgressReporter(
      state: state,
      queueManager: queueManager,
      cursors: cursors,
      pull: pull,
      attachmentSyncService: attachments,
    );
  }

  test(
    'recounts first-sync attachments at phase entry and keeps the total stable',
    () async {
      when(
        () => attachments.getPendingAttachmentCount(),
      ).thenAnswer((_) async => 0);
      when(
        () =>
            attachments.getPendingAttachmentTransferCount(includeUploads: true),
      ).thenAnswer((_) async => 400);
      final reporter = createReporter();

      await reporter.initialize(attachmentSyncEnabled: true);
      expect(state.currentStatus.totalItems, 0);

      await reporter.startAttachmentPhase(allowUploads: true);
      expect(state.currentStatus.syncedAttachments, 0);
      expect(state.currentStatus.syncingAttachmentsTotal, 400);
      expect(state.currentStatus.totalItems, 400);

      reporter.advanceAttachment();
      expect(state.currentStatus.syncedAttachments, 1);
      expect(state.currentStatus.syncingAttachmentsTotal, 400);

      reporter.advanceAttachment();
      expect(state.currentStatus.syncedAttachments, 2);
      expect(state.currentStatus.syncingAttachmentsTotal, 400);
      verify(() => attachments.getPendingAttachmentCount()).called(1);
      verify(
        () =>
            attachments.getPendingAttachmentTransferCount(includeUploads: true),
      ).called(1);
    },
  );

  test(
    'keeps an already-correct incremental attachment total unchanged',
    () async {
      when(
        () => attachments.getPendingAttachmentCount(),
      ).thenAnswer((_) async => 12);
      when(
        () =>
            attachments.getPendingAttachmentTransferCount(includeUploads: true),
      ).thenAnswer((_) async => 12);
      final reporter = createReporter();

      await reporter.initialize(attachmentSyncEnabled: true);
      expect(state.currentStatus.totalItems, 12);

      await reporter.startAttachmentPhase(allowUploads: true);
      expect(state.currentStatus.syncedAttachments, 0);
      expect(state.currentStatus.syncingAttachmentsTotal, 12);
      expect(state.currentStatus.totalItems, 12);

      reporter.advanceAttachment();
      expect(state.currentStatus.syncedAttachments, 1);
      expect(state.currentStatus.syncingAttachmentsTotal, 12);
      verify(() => attachments.getPendingAttachmentCount()).called(1);
      verify(
        () =>
            attachments.getPendingAttachmentTransferCount(includeUploads: true),
      ).called(1);
    },
  );
}
