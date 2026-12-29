// SPDX-License-Identifier: MIT
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../attachment_sync_service.dart';
import '../sync_queue_manager.dart';
import '../sync_service.dart' show SyncState, SyncStatus, SyncStatusReason;
import 'cursor_manager.dart';
import 'pull_pipeline.dart';
import 'sync_state_machine.dart';
import '../attachment_sync_operation.dart';

/// Tracks progress counters and emits `SyncStatus` updates during a full
/// `sync()` run.
///
/// One instance per `sync()` invocation. The orchestrator constructs the
/// reporter, calls [initialize] to fetch starting counts and emit the
/// opening status, then passes [advance] / [noteItemQueued] as callbacks
/// into `PushPipeline.drain` / `PullPipeline.apply` /
/// `AttachmentSyncService.syncAttachments`.
///
/// The per-phase duration fields ([pushDurationMs] etc.) are written back
/// by the orchestrator after each phase finishes — the reporter owns them
/// because they all feed into the final "Sync complete" summary log built
/// by `PostSyncHooks`.
///
/// The cursor timestamps captured during [initialize] are exposed so the
/// orchestrator's inline diagnostic logging block can reference them
/// without re-fetching from `CursorManager`.
class SyncProgressReporter {
  final SyncStateMachine _state;
  final SyncQueueManager _queueManager;
  final CursorManager _cursors;
  final PullPipeline _pull;
  final AttachmentSyncService? _attachmentSyncService;

  SyncProgressReporter({
    required SyncStateMachine state,
    required SyncQueueManager queueManager,
    required CursorManager cursors,
    required PullPipeline pull,
    AttachmentSyncService? attachmentSyncService,
  }) : _state = state,
       _queueManager = queueManager,
       _cursors = cursors,
       _pull = pull,
       _attachmentSyncService = attachmentSyncService;

  int _completed = 0;
  int _total = 0;
  int _completedAttachments = 0;
  int _attachmentTotal = 0;

  int pendingBefore = 0;
  int pendingAttachments = 0;
  Map<String, int> remoteCounts = const {};

  DateTime? lastFolderSync;
  DateTime? lastConvSync;
  DateTime? lastMsgSync;
  DateTime? lastToolDataSync;
  DateTime? lastCostEventSync;
  DateTime? lastAgentMemorySync;
  DateTime? lastAgentRunSync;

  // Written back by the orchestrator after each phase completes. Owned
  // here so PostSyncHooks reads a single source of truth.
  int pushDurationMs = 0;
  int pullDurationMs = 0;
  int attachmentDurationMs = 0;

  int get completed => _completed;
  int get total => _total;

  /// Fetch pending/remote counts, compute the initial total, log the
  /// progress-init diagnostic, and emit the opening typed status. Called once
  /// at the top of `sync()`'s try-block.
  Future<void> initialize({
    required bool attachmentSyncEnabled,
    Future<int> Function()? countAttachments,
  }) async {
    pendingBefore = await _queueManager.getPendingCount();

    lastFolderSync = await _cursors.getLastSync('folder');
    lastConvSync = await _cursors.getLastSync('conversation');
    lastMsgSync = await _cursors.getLastSync('message');
    lastToolDataSync = await _cursors.getLastSync('tool_data');
    lastCostEventSync = await _cursors.getLastSync('cost_event');
    lastAgentMemorySync = await _cursors.getLastSync('agent_memory');
    lastAgentRunSync = await _cursors.getLastSync('agent_run');
    remoteCounts = await _pull.getRemoteItemCounts(
      lastFolderSync,
      lastConvSync,
      lastMsgSync,
      lastToolDataSync,
      costEventSince: lastCostEventSync,
      agentMemorySince: lastAgentMemorySync,
      agentRunSince: lastAgentRunSync,
    );
    final remoteFolders = remoteCounts['folder'] ?? 0;
    final remoteConvs = remoteCounts['conversation'] ?? 0;
    final remoteMsgs = remoteCounts['message'] ?? 0;
    final remoteToolData = remoteCounts['tool_data'] ?? 0;
    final remoteCostEvents = remoteCounts['cost_event'] ?? 0;
    final remoteAgentMemories = remoteCounts['agent_memory'] ?? 0;
    final remoteAgentRuns = remoteCounts['agent_run'] ?? 0;
    final remoteTotal =
        remoteFolders +
        remoteConvs +
        remoteMsgs +
        remoteToolData +
        remoteCostEvents +
        remoteAgentMemories +
        remoteAgentRuns;

    final attachmentService = _attachmentSyncService;
    if (countAttachments != null) {
      pendingAttachments = await countAttachments();
    } else if (attachmentSyncEnabled && attachmentService != null) {
      pendingAttachments = await attachmentService.getPendingAttachmentCount();
    }
    _attachmentTotal = pendingAttachments;

    _total = pendingBefore + remoteTotal + pendingAttachments;

    AppLogger.instance.event(
      LogEvents.syncProgressInitObserved,
      fields: {
        'pending': LogValue.count(pendingBefore),
        'remoteFolders': LogValue.count(remoteFolders),
        'remoteConvs': LogValue.count(remoteConvs),
        'remoteMessages': LogValue.count(remoteMsgs),
        'remoteToolData': LogValue.count(remoteToolData),
        'remoteCosts': LogValue.count(remoteCostEvents),
        'remoteMemories': LogValue.count(remoteAgentMemories),
        'remoteAgentRuns': LogValue.count(remoteAgentRuns),
        'attachments': LogValue.count(pendingAttachments),
        'total': LogValue.count(_total),
      },
    );

    _state.setStatus(
      SyncStatus(
        state: SyncState.syncing,
        lastSyncTime: _state.currentStatus.lastSyncTime,
        progress: 0,
        reason: SyncStatusReason.syncing,
        totalItems: _total,
        completedItems: 0,
      ),
    );
  }

  /// Item completed in the current phase. Increments the completed counter,
  /// applies the overflow safeguard (if completed exceeds total, bump the
  /// total to match — the pipelines occasionally enqueue items the
  /// initial count didn't see), and re-emits status.
  void advance() {
    _advanceOverall();
    _state.setStatus(
      _state.currentStatus.copyWith(
        completedItems: _completed,
        totalItems: _total,
      ),
    );
  }

  /// Enter the attachment phase with counters that describe only attachment
  /// work. Recount after message push/pull has assigned sync IDs so first-sync
  /// uploads are included. The overall estimate replaces its initialize-time
  /// attachment component with the phase-entry count.
  Future<void> startAttachmentPhase({required bool allowUploads}) async {
    final initializeTimeCount = pendingAttachments;
    final attachmentService = _attachmentSyncService;
    pendingAttachments = attachmentService == null
        ? 0
        : await attachmentService.getPendingAttachmentTransferCount(
            includeUploads: allowUploads,
          );
    AttachmentSyncOperation.requireCurrent();
    _attachmentTotal = pendingAttachments;
    _total += pendingAttachments - initializeTimeCount;
    if (_total < _completed) {
      AppLogger.instance.event(
        LogEvents.syncProgressGuardDegraded,
        fields: {
          'phase': LogValue.token('attachment_recount'),
          'completed': LogValue.count(_completed),
          'total': LogValue.count(_total),
        },
      );
      _total = _completed;
    }
    _completedAttachments = 0;
    _state.setStatus(
      _state.currentStatus.copyWith(
        reason: SyncStatusReason.syncingAttachments,
        isSyncingAttachments: true,
        syncingAttachmentsTotal: _attachmentTotal,
        syncedAttachments: 0,
        totalItems: _total,
      ),
    );
  }

  /// One attachment upload or download completed.
  void advanceAttachment() {
    _advanceOverall();
    _completedAttachments++;
    if (_completedAttachments > _attachmentTotal) {
      AppLogger.instance.event(
        LogEvents.syncProgressGuardDegraded,
        fields: {
          'phase': LogValue.token('attachment_progress'),
          'completed': LogValue.count(_completedAttachments),
          'total': LogValue.count(_attachmentTotal),
        },
      );
      _attachmentTotal = _completedAttachments;
    }
    _state.setStatus(
      _state.currentStatus.copyWith(
        completedItems: _completed,
        totalItems: _total,
        syncingAttachmentsTotal: _attachmentTotal,
        syncedAttachments: _completedAttachments,
      ),
    );
  }

  void _advanceOverall() {
    _completed++;
    if (_completed > _total) {
      AppLogger.instance.event(
        LogEvents.syncProgressGuardDegraded,
        fields: {
          'phase': LogValue.token('overall'),
          'completed': LogValue.count(_completed),
          'total': LogValue.count(_total),
        },
      );
      _total = _completed;
    }
  }

  /// Item enqueued mid-stream (e.g., parent conversation enqueued by a
  /// child message push). The total grows so the progress bar stays accurate.
  void noteItemQueued() {
    _total++;
    AppLogger.instance.event(
      LogEvents.syncProgressTrace,
      fields: {
        'phase': LogValue.token('item_queued'),
        'total': LogValue.count(_total),
      },
    );
    _state.setStatus(_state.currentStatus.copyWith(totalItems: _total));
  }

  /// Pushed items will reappear when pull re-fetches them with newer
  /// `updated_at` timestamps (pull dedup skips insertion but still fires
  /// `onItemCompleted` for progress). Expand the total accordingly.
  void notePushedItemsWillEcho(int count) {
    _total += count;
  }

  /// Switch the typed progress phase. Counters are unchanged.
  void setPhase(SyncStatusReason reason) {
    _state.setStatus(_state.currentStatus.copyWith(reason: reason));
  }
}
