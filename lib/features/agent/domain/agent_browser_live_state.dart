// SPDX-License-Identifier: MIT
import 'dart:typed_data';

/// A navigation the user asks for while they hold control of the browser.
enum AgentBrowserUserNavigation { back, forward, reload, open }

/// The safe browser state shown while an agent run is active.
class AgentBrowserLiveState {
  const AgentBrowserLiveState({
    required this.sessionId,
    required this.runId,
    this.url,
    this.title,
    this.loading = false,
    this.canGoBack = false,
    this.canGoForward = false,
    this.inTakeover = false,
    this.pendingDialog,
    this.thumbnail,
  });

  final String sessionId;
  final int runId;
  final Uri? url;
  final String? title;
  final bool loading;
  final bool canGoBack;
  final bool canGoForward;
  final bool inTakeover;
  final AgentBrowserDialog? pendingDialog;

  /// A bounded JPEG preview. It never contains the full browser image.
  final Uint8List? thumbnail;

  AgentBrowserLiveState copyWith({
    Uri? url,
    String? title,
    bool? loading,
    bool? canGoBack,
    bool? canGoForward,
    bool? inTakeover,
    AgentBrowserDialog? pendingDialog,
    bool clearPendingDialog = false,
    Uint8List? thumbnail,
  }) => AgentBrowserLiveState(
    sessionId: sessionId,
    runId: runId,
    url: url ?? this.url,
    title: title ?? this.title,
    loading: loading ?? this.loading,
    canGoBack: canGoBack ?? this.canGoBack,
    canGoForward: canGoForward ?? this.canGoForward,
    inTakeover: inTakeover ?? this.inTakeover,
    pendingDialog: clearPendingDialog
        ? null
        : pendingDialog ?? this.pendingDialog,
    thumbnail: thumbnail ?? this.thumbnail,
  );
}

/// Local-only page content and the exact native authority for one answer.
/// Never serialize this object into diagnostics or persisted run state.
class AgentBrowserDialog {
  const AgentBrowserDialog({
    required this.sessionId,
    required this.tabId,
    required this.pageId,
    required this.id,
    required this.type,
    required this.message,
    required this.origin,
    this.defaultValue = '',
  });

  final String sessionId;
  final String tabId;
  final String pageId;
  final String id;
  final String type;
  final String message;
  final String defaultValue;
  final String origin;

  bool sameDialog(AgentBrowserDialog? other) =>
      other != null &&
      sessionId == other.sessionId &&
      tabId == other.tabId &&
      pageId == other.pageId &&
      id == other.id;

  static AgentBrowserDialog? fromNative(
    String sessionId,
    Map<String, Object?> value,
    Uri? pageUrl,
  ) {
    if (value['pending'] != true ||
        value['unknown'] == true ||
        value['dialog_id'] is! String ||
        value['tab_id'] is! String ||
        value['page_id'] is! String ||
        !const {
          'alert',
          'confirm',
          'prompt',
          'beforeunload',
        }.contains(value['type'])) {
      return null;
    }
    final url =
        (value['origin'] is String
            ? Uri.tryParse(value['origin'] as String)
            : null) ??
        pageUrl;
    final origin =
        url != null &&
            url.hasAuthority &&
            (url.scheme == 'https' || url.scheme == 'http')
        ? url.origin
        : '';
    return AgentBrowserDialog(
      sessionId: sessionId,
      tabId: value['tab_id'] as String,
      pageId: value['page_id'] as String,
      id: value['dialog_id'] as String,
      type: value['type'] as String,
      message: value['message'] as String? ?? '',
      defaultValue: value['defaultValue'] as String? ?? '',
      origin: origin,
    );
  }
}
