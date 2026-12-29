/// Pure lease rule used where a platform cannot isolate WebView cookie jars.
class BrowserSessionAdmission {
  BrowserSessionAdmission({required this.serializeSessions});

  final bool serializeSessions;
  String? _activeSessionId;
  Future<void> Function()? _retiredCleanup;
  Future<void>? _recovery;

  String? get activeSessionId => _activeSessionId;

  /// Only explicit retirement makes the old owner eligible for recovery.
  bool get hasRetiredCleanup => _retiredCleanup != null;

  bool tryAcquire(String sessionId) {
    if (!serializeSessions) return true;
    if (_activeSessionId != null) return false;
    _activeSessionId = sessionId;
    return true;
  }

  void release(String sessionId) {
    if (serializeSessions && _activeSessionId == sessionId) {
      _activeSessionId = null;
      _retiredCleanup = null;
    }
  }

  void retainRetiredCleanup(String sessionId, Future<void> Function() cleanup) {
    if (serializeSessions && _activeSessionId == sessionId) {
      _retiredCleanup = cleanup;
    }
  }

  /// Trusted facade teardown can join an old failed owner after reconstruction.
  /// Active pages never register this capability and are never closed here.
  Future<void> recoverRetiredCleanup() {
    final joining = _recovery;
    if (joining != null) return joining;
    final cleanup = _retiredCleanup;
    if (cleanup == null) return Future<void>.value();
    late final Future<void> owned;
    owned = Future<void>.sync(cleanup).whenComplete(() {
      if (identical(_recovery, owned)) _recovery = null;
    });
    _recovery = owned;
    return owned;
  }
}
