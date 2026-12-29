// SPDX-License-Identifier: MIT
/// Statistics about the sync queue
class SyncQueueStats {
  final int pendingCount;
  final int failedCount;
  final int totalCount;
  final Map<String, int> countByEntityType;
  final Map<String, int> countByOperation;

  SyncQueueStats({
    required this.pendingCount,
    required this.failedCount,
    required this.totalCount,
    required this.countByEntityType,
    required this.countByOperation,
  });
}
