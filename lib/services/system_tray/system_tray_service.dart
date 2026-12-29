// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/async/bounded.dart';
import '../analytics/sentry_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../window/desktop_exit_guard.dart';
import '../window/window_state_service.dart';
import '../voice/voice_providers.dart';

/// Awaits one desktop exit step for at most [within].
///
/// Closing the window or quitting from the tray must end the process even
/// when a plugin or native call never answers. A missed deadline is logged
/// once as [LogEvents.uiActionTimedOut] with `operation=desktop_exit` and the
/// step's [phase]; the exit then continues with [fallback] while the step may
/// still finish on its own. Steps report their own failures, so [boundedOr]
/// logs only an unexpected one and still continues the exit.
///
/// Known limit: Dart timers bound asynchronous waits only. A step that blocks
/// the exit isolate synchronously, such as a native Unix lock release on that
/// isolate, also stops this deadline; the exit log drain releases its history
/// lock on a worker isolate for that reason.
Future<T> awaitDesktopExitStep<T>(
  Future<T> Function() step, {
  required String phase,
  required Duration within,
  required T fallback,
}) => boundedOr<T>(
  Future<T>.sync(step),
  fallback: fallback,
  within: within,
  onFailure: LogEvents.uiActionTimedOut,
  fields: {
    'operation': LogValue.token('desktop_exit'),
    'phase': LogValue.token(phase),
  },
);

/// Service for managing system tray behavior (desktop only).
///
/// Features:
/// - Minimize to tray on window close (when enabled in settings)
/// - System tray icon with context menu
/// - Click tray icon to restore window
class SystemTrayService with TrayListener {
  SystemTrayService({
    SentryService? sentry,
    CrashReportingPort? diagnostics,
    Future<void> Function()? beforeExit,
    this.exitGuard,
    @visibleForTesting AskToQuit? askToQuit,
    @visibleForTesting void Function(int)? exitProcess,
  }) : _diagnostics = diagnostics ?? platformDiagnostics,
       _sentry = sentry,
       _beforeExit = beforeExit,
       _askToQuit = askToQuit,
       _exitProcess = exitProcess;

  /// Running work the user is asked about before the tray Quit exits; set
  /// from `main.dart` to the guard the window close uses.
  DesktopExitGuard? exitGuard;

  final AskToQuit? _askToQuit;
  final SentryService? _sentry;
  final CrashReportingPort _diagnostics;
  final Future<void> Function()? _beforeExit;
  final void Function(int)? _exitProcess;
  Future<void>? _exitPreparation;
  Future<void>? _exit;

  static const _minimizeToTrayKey = 'minimize_to_tray';

  // Exit-step deadlines. Owned work covers one 4 s Linux speech command and
  // its socket close; native tray and window calls normally answer at once.
  static const _ownedWorkCloseBudget = Duration(seconds: 5);
  static const _trayIconRemoveBudget = Duration(seconds: 1);
  static const _windowDestroyBudget = Duration(seconds: 3);

  static const _linuxDesktop = MethodChannel('com.marko.unboundchat/desktop');

  bool _hiddenInTray = false;
  bool _minimizeToTray = false;
  bool _isInitialized = false;
  bool _trayIconVisible = false;
  bool _isQuitting = false;
  String? _cachedIconPath;

  /// Whether the app should minimize to tray instead of closing
  bool get minimizeToTray => _minimizeToTray;

  /// Whether the app is in the process of quitting
  bool get isQuitting => _isQuitting;

  /// Whether the service is available on this platform
  bool get isAvailable =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  /// Whether the quit question may point to Minimize to Tray. Linux checks
  /// its tray host only on a native call, so the pointer stays hidden there.
  bool get canKeepWorkingInTray => isAvailable && !Platform.isLinux;

  /// Initialize the service (call from main.dart)
  Future<void> initialize() async {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayInitializeTrace,
      fields: {
        'phase': LogValue.token('called'),
        'available': LogValue.flag(isAvailable),
        'initialized': LogValue.flag(_isInitialized),
      },
    );

    if (!isAvailable) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayInitializeTrace,
        fields: {'phase': LogValue.token('platform_unavailable')},
      );
      return;
    }

    if (_isInitialized) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayInitializeTrace,
        fields: {'phase': LogValue.token('already_initialized')},
      );
      return;
    }

    try {
      // Load preference
      final prefs = await SharedPreferences.getInstance();
      _minimizeToTray = prefs.getBool(_minimizeToTrayKey) ?? false;
      AppLogger.instance.event(
        LogEvents.uiSystemTrayPreferenceLoadTrace,
        fields: {'enabled': LogValue.flag(_minimizeToTray)},
      );

      // Pre-resolve icon path so minimize-to-tray is instant
      if (_minimizeToTray) {
        _cachedIconPath = await _resolveIconPath();
        AppLogger.instance.event(
          LogEvents.uiSystemTrayIconResolveTrace,
          fields: {
            'phase': LogValue.token('cached'),
            'hasIcon': LogValue.flag(_cachedIconPath != null),
          },
        );
      }

      if (Platform.isLinux) {
        _linuxDesktop.setMethodCallHandler((call) async {
          if (call.method == 'onTrayUnavailable' && _hiddenInTray) {
            await showWindow();
          }
        });
      }

      // Register as tray listener
      trayManager.addListener(this);
      AppLogger.instance.event(
        LogEvents.uiSystemTrayInitializeTrace,
        fields: {'phase': LogValue.token('listener_registered')},
      );

      _isInitialized = true;
      AppLogger.instance.event(LogEvents.uiSystemTrayInitializeOk);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayInitializeFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Update the minimize to tray preference
  Future<void> setMinimizeToTray(bool value) async {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayPreferenceSetObserved,
      fields: {'enabled': LogValue.flag(value)},
    );
    _minimizeToTray = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_minimizeToTrayKey, value);

    // Pre-cache icon path when enabling, clear when disabling
    if (value && _cachedIconPath == null) {
      _cachedIconPath = await _resolveIconPath();
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconResolveTrace,
        fields: {
          'phase': LogValue.token('cached'),
          'hasIcon': LogValue.flag(_cachedIconPath != null),
        },
      );
    }

    // If disabled and tray icon is visible, remove it
    if (!value && _trayIconVisible) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconRemoveTrace,
        fields: {'phase': LogValue.token('feature_disabled')},
      );
      await _removeTrayIcon();
    }
  }

  /// Handle window close request
  /// Returns true if the app should be hidden instead of closed
  Future<bool> handleCloseRequest() async {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayCloseRequestObserved,
      fields: {
        'minimizeEnabled': LogValue.flag(_minimizeToTray),
        'quitting': LogValue.flag(_isQuitting),
      },
    );

    // Defense-in-depth: if we're already quitting, don't
    // re-enter the close/hide logic
    if (_isQuitting) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayCloseRequestTrace,
        fields: {'phase': LogValue.token('already_quitting')},
      );
      return false;
    }

    if (!isAvailable) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayCloseRequestTrace,
        fields: {'phase': LogValue.token('platform_unavailable')},
      );
      return false;
    }

    if (!_minimizeToTray) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayCloseRequestTrace,
        fields: {'phase': LogValue.token('feature_disabled')},
      );
      // Clean up tray icon if it exists
      if (_trayIconVisible) {
        await _removeTrayIcon();
      }
      return false;
    }

    if (Platform.isLinux && !await _hasLinuxTrayHost()) return false;

    try {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayWindowHideTrace,
        fields: {'phase': LogValue.token('starting')},
      );
      // A working restore control must exist before hiding the window.
      await _showTrayIcon();
      if (!_trayIconVisible) return false;
      await windowManager.hide();
      _hiddenInTray = true;
      if (Platform.isLinux && !await _hasLinuxTrayHost()) {
        await showWindow();
        return true;
      }
      AppLogger.instance.event(LogEvents.uiSystemTrayWindowHideOk);
      _sentry?.setTag('window_visible', 'false');
      return true; // Prevent default close
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayWindowHideFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return false;
    }
  }

  Future<bool> _hasLinuxTrayHost() async {
    try {
      return await _linuxDesktop
              .invokeMethod<bool>('isTrayAvailable')
              .timeout(const Duration(seconds: 2)) ??
          false;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconShowFailed,
        fields: {'phase': LogValue.token('host_check')},
        error: error,
      );
      return false;
    }
  }

  /// Show the window (used when clicking tray icon or notification)
  Future<void> showWindow() async {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayWindowShowTrace,
      fields: {'phase': LogValue.token('called')},
    );
    if (!isAvailable) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayWindowShowTrace,
        fields: {'phase': LogValue.token('platform_unavailable')},
      );
      return;
    }

    try {
      await windowManager.show();
      _hiddenInTray = false;
      await windowManager.focus();
      // Remove tray icon when window is shown
      await _removeTrayIcon();
      AppLogger.instance.event(LogEvents.uiSystemTrayWindowShowOk);
      _sentry?.setTag('window_visible', 'true');
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayWindowShowFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Finish owned desktop work once before either window-close or tray-quit.
  Future<void> prepareToExit() => _exitPreparation ??= _prepareToExit();

  Future<void> _prepareToExit() async {
    final beforeExit = _beforeExit;
    if (beforeExit == null) return;
    await awaitDesktopExitStep<void>(
      () async {
        try {
          await beforeExit();
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiSystemTrayQuitDegraded,
            fields: {'phase': LogValue.token('owned_work_close')},
            error: error,
            stackTrace: stackTrace,
          );
        }
      },
      phase: 'owned_work_close',
      within: _ownedWorkCloseBudget,
      fallback: null,
    );
  }

  /// The desktop exit already claimed by either the tray or window listener.
  Future<void>? get pendingExit => _exit;

  /// Claim the desktop exit, or join the request that already owns it.
  Future<void> exitOnce(Future<void> Function() action) =>
      _exit ??= Future<void>.microtask(() async {
        try {
          await action();
        } catch (error) {
          _exit = null;
          rethrow;
        }
      });

  /// Drain local logs and close the selected diagnostics port.
  Future<void> flushDiagnosticsBeforeExit() =>
      SentryService.prepareDiagnosticsForExit(_diagnostics);

  /// Quit the application (from tray menu).
  ///
  /// Performs a graceful shutdown: flush Sentry, remove tray icon,
  /// then destroy the window through the proper Win32 message loop
  /// BEFORE calling exit(). This prevents an ACCESS_VIOLATION in
  /// DefWindowProcW that occurs when exit(0) tears down the Flutter
  /// engine while the hidden window's HWND still has pending messages.
  ///
  /// With work running, the window comes to the front and the user is asked
  /// first; Keep working leaves the app running. While a window close is
  /// asking or stopping its work, the Quit only fronts the window.
  Future<void> quitApp() {
    if (_exit case final pending?) return pending;
    if (desktopExitNeedsConfirm(exitGuard)) return _quitAfterAsking();
    _isQuitting = true;
    return exitOnce(_quitApp);
  }

  Future<void> _quitAfterAsking() async {
    final quit = await confirmDesktopExit(
      exitGuard,
      trayAvailable: canKeepWorkingInTray,
      showWindow: showWindow,
      askToQuit: _askToQuit,
    );
    if (!quit) return;
    if (_exit case final pending?) return pending;
    _isQuitting = true;
    return exitOnce(_quitApp);
  }

  Future<void> _quitApp() async {
    AppLogger.instance.event(LogEvents.uiSystemTrayQuitStarted);
    _hiddenInTray = false;
    await prepareToExit();

    // Remove tray icon (best-effort, don't block on failure)
    await awaitDesktopExitStep<void>(
      () async {
        try {
          await _removeTrayIcon();
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.uiSystemTrayQuitDegraded,
            fields: {'phase': LogValue.token('icon_remove')},
            error: e,
            localErrorDetail: true,
          );
        }
      },
      phase: 'icon_remove',
      within: _trayIconRemoveBudget,
      fallback: null,
    );

    // Save window state before teardown
    await WindowStateService.saveWindowStateBeforeExit();

    await flushDiagnosticsBeforeExit();
    // Native destruction can end the process before the Dart fallback runs.
    // Drain any logs produced during diagnostics close before handing off.
    await SentryService.drainLocalLogsForExit();

    // Destroy the window through the proper Win32 path while the
    // Flutter engine is still alive. Without this, exit(0) frees
    // engine data first, then Windows destroys the orphaned HWND
    // and crashes reading freed memory in DefWindowProcW.
    final destroySettled = await awaitDesktopExitStep<bool>(
      () async {
        try {
          await windowManager.setPreventClose(false);
          await windowManager.destroy();
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.uiSystemTrayQuitDegraded,
            fields: {'phase': LogValue.token('window_destroy')},
            error: e,
            localErrorDetail: true,
          );
          await SentryService.drainLocalLogsForExit();
        }
        return true;
      },
      phase: 'window_destroy',
      within: _windowDestroyBudget,
      fallback: false,
    );
    // The deadline event is logged after the last drain.
    if (!destroySettled) await SentryService.drainLocalLogsForExit();

    // Fallback: if destroy() didn't terminate the process
    // (e.g., non-Windows platform), exit directly.
    final exitProcess = _exitProcess;
    if (exitProcess != null) return exitProcess(0);
    exit(0);
  }

  /// Resolve the platform-appropriate icon path.
  ///
  /// In production builds, the icon is bundled next to the
  /// executable. In development, use the project-relative path.
  Future<String> _resolveIconPath() async {
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final bundledPath =
          '$exeDir'
          '\\data\\flutter_assets\\assets\\icons\\app_icon.ico';
      const devPath = 'windows/runner/resources/app_icon.ico';

      if (await File(bundledPath).exists()) {
        AppLogger.instance.event(
          LogEvents.uiSystemTrayIconResolveTrace,
          fields: {'phase': LogValue.token('bundled')},
        );
        return bundledPath;
      } else {
        AppLogger.instance.event(
          LogEvents.uiSystemTrayIconResolveTrace,
          fields: {'phase': LogValue.token('development')},
        );
        return devPath;
      }
    } else if (defaultTargetPlatform == TargetPlatform.macOS) {
      return 'assets/icons/logo.png';
    } else {
      return '${File(Platform.resolvedExecutable).parent.path}'
          '/data/flutter_assets/assets/icons/logo.png';
    }
  }

  /// Show the system tray icon
  Future<void> _showTrayIcon() async {
    if (_trayIconVisible) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconShowTrace,
        fields: {'phase': LogValue.token('already_visible')},
      );
      return;
    }

    try {
      // Use cached path or resolve on first call
      final iconPath = _cachedIconPath ??= await _resolveIconPath();
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconShowTrace,
        fields: {'phase': LogValue.token('setting')},
      );

      await trayManager.setIcon(iconPath);

      // Set context menu
      final menu = Menu(
        items: [
          MenuItem(key: 'show', label: 'Show UnboundChat'),
          MenuItem.separator(),
          MenuItem(key: 'quit', label: 'Quit'),
        ],
      );
      await trayManager.setContextMenu(menu);
      if (!Platform.isLinux) {
        await trayManager.setToolTip('UnboundChat');
      }

      _trayIconVisible = true;
      AppLogger.instance.event(LogEvents.uiSystemTrayIconShowOk);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconShowFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Remove the system tray icon
  Future<void> _removeTrayIcon() async {
    if (!_trayIconVisible) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconRemoveTrace,
        fields: {'phase': LogValue.token('not_visible')},
      );
      return;
    }

    try {
      await trayManager.destroy();
      _trayIconVisible = false;
      AppLogger.instance.event(LogEvents.uiSystemTrayIconRemoveOk);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiSystemTrayIconRemoveFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  // TrayListener callbacks

  @override
  void onTrayIconMouseDown() {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayIconClickTrace,
      fields: {'button': LogValue.token('left')},
    );
    // Left-click on tray icon: show window
    showWindow();
  }

  @override
  void onTrayIconRightMouseDown() {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayIconClickTrace,
      fields: {'button': LogValue.token('right')},
    );
    // Right-click: show context menu (handled by tray_manager)
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    AppLogger.instance.event(
      LogEvents.uiSystemTrayMenuActionObserved,
      fields: {'action': LogValue.token(menuItem.key ?? 'unknown')},
    );
    switch (menuItem.key) {
      case 'show':
        showWindow();
        break;
      case 'quit':
        quitApp();
        break;
    }
  }
}

/// Provider for [SystemTrayService]. Construction is desktop-only;
/// mobile callers should simply not read this provider. Tagging
/// crash reports with the current window state is best-effort — the
/// provider passes [sentryServiceProvider] in so the tray service
/// doesn't reach back into the singleton.
final systemTrayServiceProvider = Provider<SystemTrayService>((ref) {
  return SystemTrayService(
    sentry: ref.watch(sentryServiceProvider),
    beforeExit: Platform.isLinux
        ? () async {
            if (ref.exists(textToSpeechServiceProvider)) {
              await ref.read(textToSpeechServiceProvider).close();
            }
          }
        : null,
  );
});
