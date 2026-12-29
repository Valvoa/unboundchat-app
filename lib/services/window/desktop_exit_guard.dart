// SPDX-License-Identifier: MIT
import '../../core/navigation/navigator_keys.dart';
import '../../shared/widgets/quit_while_working_dialog.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../system_tray/system_tray_service.dart';

/// The running work a desktop exit would cut: agent tasks, tool runs and
/// streaming answers of this process.
abstract interface class DesktopExitGuard {
  /// Number of chats with a turn starting, running or finishing.
  int get runningWorkCount;

  /// Asks every running turn to stop; completes when they settle.
  Future<void> stopRunningWork();
}

/// Asks the user what to do with [count] chats still working.
typedef AskToQuit = Future<QuitChoice> Function(int count);

const _stopWorkBudget = Duration(seconds: 3);

// One quit question at a time, shared by the window close and the tray Quit.
// It stays set while Stop and quit stops the work, until that exit goes on.
bool _asking = false;

/// Whether a desktop exit must pass [confirmDesktopExit] first: work is
/// running, or another exit is asking or stopping its work.
bool desktopExitNeedsConfirm(DesktopExitGuard? guard) =>
    guard != null && (_asking || guard.runningWorkCount > 0);

/// Whether a desktop exit may go ahead.
///
/// Without running work the exit goes ahead at once, as it does before the
/// UI is built. Otherwise [showWindow] brings the window to the front and the
/// user is asked once: Keep working cancels the exit; Stop and quit stops the
/// work, waiting at most [_stopWorkBudget], and lets the exit go ahead. A
/// second exit while the question is open or its work is stopping brings the
/// window to the front again and is cancelled, so only the first one exits.
///
/// While app lock covers the app, the front window shows the lock screen and
/// the question waits under it; it appears once the user unlocks.
Future<bool> confirmDesktopExit(
  DesktopExitGuard? guard, {
  required bool trayAvailable,
  required Future<void> Function() showWindow,
  AskToQuit? askToQuit,
}) async {
  if (guard == null) return true;
  if (_asking) {
    await showWindow();
    return false;
  }
  final count = guard.runningWorkCount;
  if (count == 0) return true;
  final ask = askToQuit ?? _dialogAsk(trayAvailable);
  if (ask == null) return true;
  _asking = true;
  try {
    await showWindow();
    _logClose('asked_running_work', count: count);
    if (await ask(count) == QuitChoice.keepWorking) {
      _logClose('kept_working');
      return false;
    }
    _logClose('stopped_and_quit');
    await awaitDesktopExitStep<void>(
      guard.stopRunningWork,
      phase: 'stop_work',
      within: _stopWorkBudget,
      fallback: null,
    );
    return true;
  } finally {
    _asking = false;
  }
}

AskToQuit? _dialogAsk(bool trayAvailable) {
  if (appNavigatorKey.currentContext == null) return null;
  return (count) {
    final context = appNavigatorKey.currentContext;
    // The UI went away while the window came to the front: exit as before.
    if (context == null) return Future.value(QuitChoice.stopAndQuit);
    return showQuitWhileWorkingDialog(
      context,
      count: count,
      trayAvailable: trayAvailable,
    );
  };
}

void _logClose(String result, {int? count}) => AppLogger.instance.event(
  LogEvents.uiWindowCloseObserved,
  fields: {
    'result': LogValue.token(result),
    if (count != null) 'count': LogValue.count(count),
  },
);
