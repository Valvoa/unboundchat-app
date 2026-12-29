/// Close-only authority used by turn owners when their turn ends.
abstract interface class BrowserRunCleanup {
  /// A bounded join keeps unfinished native cleanup owned for the next open.
  Future<void> closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  });
}
