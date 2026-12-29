// SPDX-License-Identifier: MIT
part of 'settings_sync_service.dart';

extension _PersonaPush on SettingsSyncOrchestrator {
  Future<bool> _mergeCloudPromptsBeforePush(Map<String, dynamic>? cloud) async {
    if (cloud == null) return true;
    if (!isSupportedPromptsDocument(cloud)) {
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: _logFields('system_prompts', reason: 'unsupported_document'),
      );
      return false;
    }
    // A newer item can live inside an older document envelope. Merge each
    // item and tombstone before comparing hashes or uploading the whole doc.
    await _ref
        .read(systemPromptRepositoryProvider)
        .importPromptsDocument(cloud);
    return true;
  }

  Future<bool> _pushReconciledSystemPrompts({
    ({Map<String, dynamic>? document, int revision})? initialSnapshot,
    bool alreadyMerged = false,
    void Function(String)? onPushed,
  }) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final snapshot = attempt == 0 && initialSnapshot != null
          ? initialSnapshot
          : await _syncService.pullSystemPromptsSnapshot();
      if (snapshot == null) return false;
      if (!(attempt == 0 && alreadyMerged) &&
          !await _mergeCloudPromptsBeforePush(snapshot.document)) {
        return false;
      }
      final prompts = await _ref
          .read(systemPromptRepositoryProvider)
          .exportPromptsDocument();
      final sentHash = SettingsSyncOrchestrator.computeContentHash(prompts);
      try {
        final pushed = await _syncService.pushSystemPromptsIfRevision(
          prompts,
          snapshot.revision,
        );
        if (pushed) onPushed?.call(sentHash);
        return pushed;
      } on SettingsPushConflictException {
        if (attempt == 2) rethrow;
      }
    }
    throw const SettingsPushConflictException();
  }
}
