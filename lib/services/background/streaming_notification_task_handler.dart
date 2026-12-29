// SPDX-License-Identifier: MIT
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// The foreground plugin delivers buttons in its task isolate. Keep request
/// ownership in the main engine; this isolate forwards only the action token.
@pragma('vm:entry-point')
void streamingNotificationTaskEntrypoint() {
  FlutterForegroundTask.setTaskHandler(StreamingNotificationTaskHandler());
}

/// Forwards foreground-notification cancellation tokens to the main engine.
///
/// The task isolate owns no streaming requests; the main engine validates the
/// token and cancels only its matching active request.
class StreamingNotificationTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationButtonPressed(String id) {
    if (id.startsWith('cancel:')) FlutterForegroundTask.sendDataToMain(id);
  }
}
