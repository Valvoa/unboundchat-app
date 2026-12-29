// SPDX-License-Identifier: MIT
typedef FirstTokenObserver =
    void Function(
      String route,
      String provider,
      Duration elapsed,
      int promptTokens,
      int toolCalls,
    );

/// Content-free observations only; this state never grants tool authority.
class TurnAnalytics {
  TurnAnalytics({
    this.composerAsked = false,
    this.scheduled = false,
    this.permissionAllowed = false,
  });

  /// Restores only observations; permission authority remains in run metadata.
  factory TurnAnalytics.fromParked(
    Map<String, dynamic> metadata,
    Map<String, Object?> continuation,
  ) {
    final saved = continuation['analyticsMeasurement'];
    final measurement = saved is Map ? saved : const <String, Object?>{};
    return TurnAnalytics(
        composerAsked: metadata['analyticsComposerAsked'] == true,
        permissionAllowed: metadata['analyticsPermissionAllowed'] == true,
      )
      ..firstTokenSeen = measurement['firstTokenSeen'] == true
      ..turnStartedAt = DateTime.tryParse(
        measurement['turnStartedAt'] as String? ?? '',
      )
      ..toolCalls = measurement['toolCalls'] as int? ?? 0;
  }

  Map<String, Object?> toMeasurementJson() => {
    'firstTokenSeen': firstTokenSeen,
    'turnStartedAt': turnStartedAt?.toUtc().toIso8601String(),
    'toolCalls': toolCalls,
  };

  bool firstTokenSeen = false;
  DateTime? turnStartedAt;
  final bool composerAsked;
  final bool scheduled;
  bool permissionAllowed;
  int toolCalls = 0;
  bool get asked => composerAsked || permissionAllowed || scheduled;
}

/// Classifies names locally. Dynamic server/tool names never leave this map.
String? toolAnalyticsFamily(String name) {
  if (name.startsWith('browser_')) return 'browser';
  if (name.startsWith('mcp__google_') || name.startsWith('mcp__gmail__')) {
    return 'google';
  }
  if (name.startsWith('mcp__')) return 'mcp';
  return switch (name) {
    'web_search' || 'web_extract' => 'web',
    'read_file' ||
    'write_file' ||
    'patch' ||
    'search_files' ||
    'file_manage' ||
    'pdf_read' => 'files',
    'document_write' || 'ocr_extract' || 'ui_annotate' => 'documents',
    'vision_analyze' ||
    'image_generate' ||
    'text_to_speech' ||
    'transcribe_audio' => 'media',
    'execute_code' => 'code',
    'terminal' || 'process' || 'ssh_download' || 'ssh_upload' => 'ssh',
    'tool_search' || 'tool_describe' || 'tool_call' => 'mcp',
    'memory' || 'session_search' => 'memory',
    'skills_list' || 'skill_view' || 'skill_manage' => 'skills',
    'tasks' || 'reminder' || 'send_notification' => 'tasks',
    'cronjob' => 'schedule',
    'delegate_task' => 'delegate',
    'todo_list' || 'clarify' => 'core',
    _ => null,
  };
}
