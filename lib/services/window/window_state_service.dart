// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:screen_retriever/screen_retriever.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:win32/win32.dart' as win32;
import 'package:window_manager/window_manager.dart';

import '../../core/config/theme.dart';
import '../analytics/sentry_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/startup_zone_errors.dart';
import '../system_tray/system_tray_service.dart';
import 'desktop_exit_guard.dart';

/// The window's outer rectangle in physical pixels.
///
/// window_manager converts bounds with the device-pixel ratio Dart sees at the
/// time of each call, so with monitors at different scales a rectangle saved
/// on one monitor is re-applied somewhere else. Physical pixels need no ratio.
abstract interface class PhysicalWindowBounds {
  /// The current outer rectangle, or null when it cannot be read.
  Rect? read();

  /// Moves and sizes the window to exactly [bounds]; throws on failure.
  void apply(Rect bounds);

  /// The work area of every monitor.
  List<Rect> workAreas();
}

/// [PhysicalWindowBounds] through Win32 on the Flutter runner window.
final class _Win32PhysicalWindowBounds implements PhysicalWindowBounds {
  const _Win32PhysicalWindowBounds();

  static Rect _toRect(win32.RECT rect) => Rect.fromLTRB(
    rect.left.toDouble(),
    rect.top.toDouble(),
    rect.right.toDouble(),
    rect.bottom.toDouble(),
  );

  @override
  Rect? read() {
    final hwnd = WindowStateService._getHwnd();
    if (hwnd == 0) return null;
    final rect = calloc<win32.RECT>();
    try {
      if (win32.GetWindowRect(hwnd, rect) == 0) return null;
      return _toRect(rect.ref);
    } finally {
      calloc.free(rect);
    }
  }

  @override
  void apply(Rect bounds) {
    final hwnd = WindowStateService._getHwnd();
    if (hwnd == 0) throw StateError('window handle not found');
    // Moving onto a monitor with another scale sends WM_DPICHANGED, and the
    // runner resizes the window to the rectangle Windows suggests. The second
    // call starts on the target monitor, so it keeps the exact size.
    for (var pass = 0; pass < 2; pass++) {
      final moved = win32.SetWindowPos(
        hwnd,
        0,
        bounds.left.round(),
        bounds.top.round(),
        bounds.width.round(),
        bounds.height.round(),
        win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
      );
      if (moved == 0) throw StateError('SetWindowPos failed');
    }
  }

  @override
  List<Rect> workAreas() {
    final areas = <Rect>[];
    final info = calloc<win32.MONITORINFO>();
    info.ref.cbSize = sizeOf<win32.MONITORINFO>();
    final callback = NativeCallable<win32.MONITORENUMPROC>.isolateLocal((
      int monitor,
      int hdc,
      Pointer<NativeType> rect,
      int data,
    ) {
      if (win32.GetMonitorInfo(monitor, info) != 0) {
        areas.add(_toRect(info.ref.rcWork));
      }
      return win32.TRUE;
    }, exceptionalReturn: win32.FALSE);
    try {
      if (win32.EnumDisplayMonitors(0, nullptr, callback.nativeFunction, 0) ==
          0) {
        throw StateError('EnumDisplayMonitors failed');
      }
    } finally {
      callback.close();
      calloc.free(info);
    }
    return areas;
  }
}

/// Service to persist and restore window state (size, position).
///
/// On Windows 11, enables Mica on the native title bar only (not the
/// client area) and manages title bar accent color via DWM APIs.
class WindowStateService {
  static const String _key = 'window_state';
  static const String _physicalKey = 'physical';
  static const double _defaultWidth = 1280;
  static const double _defaultHeight = 720;
  static const double _minWidth = 400;
  static const double _minHeight = 600;

  // Keep enough of the window's top edge accessible to grab its title bar.
  static const double _minimumVisibleGrabMargin = 48;

  /// Cached HWND for DWM API calls.
  static int? _hwnd;

  /// The app's current accent color for title bar.
  /// Stored statically so focus/blur handlers can access it
  /// without coupling to Riverpod.
  static Color? _appAccentColor;

  /// Last focus state reported by the desktop window manager.
  ///
  /// Desktop notifications use this instead of app lifecycle state, which
  /// remains `resumed` while the window is minimized or behind another app.
  static bool _isFocused = false;

  static bool get isFocused => _isFocused;

  /// Windows keeps window geometry in physical pixels; elsewhere the
  /// window_manager bounds are used as they are.
  static PhysicalWindowBounds? _platformPhysicalBounds() =>
      Platform.isWindows ? const _Win32PhysicalWindowBounds() : null;

  /// Initialize window manager and restore saved state
  static Future<void> initialize({
    Future<List<Display>> Function()? getAllDisplays,
    Future<Display> Function()? getPrimaryDisplay,
    Future<Offset> Function()? getCursorScreenPoint,
    @visibleForTesting PhysicalWindowBounds? physicalBounds,
  }) async {
    // Only run on desktop platforms
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
      return;
    }

    await windowManager.ensureInitialized();

    const WindowOptions options = WindowOptions(
      size: Size(_defaultWidth, _defaultHeight),
      minimumSize: Size(_minWidth, _minHeight),
      center: true,
      // Opaque background — Flutter owns its own surface
      backgroundColor: Color(0xFF1C1C1C),
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.normal,
      title: 'UnboundChat',
    );

    await windowManager.waitUntilReadyToShow(options, () async {
      // CRITICAL: Prevent automatic window close so we can
      // handle it ourselves (save state, minimize to tray)
      await windowManager.setPreventClose(true);
      AppLogger.instance.event(
        LogEvents.uiWindowInitializationTrace,
        fields: {'manualClose': LogValue.flag(true)},
      );

      // Apply Windows 11 visual effects (Mica title bar)
      if (Platform.isWindows) {
        await _applyWindowsEffects();
      }

      // Try to restore saved state
      final allDisplays = getAllDisplays ?? screenRetriever.getAllDisplays;
      final restored = await _restoreWindowState(
        getAllDisplays: allDisplays,
        physicalBounds: physicalBounds ?? _platformPhysicalBounds(),
      );

      if (!restored) {
        await _applyDefaultBounds(
          getAllDisplays: allDisplays,
          getPrimaryDisplay:
              getPrimaryDisplay ?? screenRetriever.getPrimaryDisplay,
          getCursorScreenPoint:
              getCursorScreenPoint ?? screenRetriever.getCursorScreenPoint,
        );
      }

      await windowManager.show();
      await windowManager.focus();
      _isFocused = true;
    });
  }

  // ─── Windows DWM integration ─────────────────────────────

  /// Find and cache the Flutter window HWND.
  static int _getHwnd() {
    if (_hwnd != null) return _hwnd!;
    final className = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    final windowName = 'UnboundChat'.toNativeUtf16();
    try {
      _hwnd = win32.FindWindow(className, windowName);
      if (_hwnd == 0) _hwnd = null;
    } finally {
      calloc.free(className);
      calloc.free(windowName);
    }
    return _hwnd ?? 0;
  }

  /// Apply Windows 11 Mica effect to the **title bar only**.
  ///
  /// Strategy:
  /// 1. `flutter_acrylic` enables Mica + calls
  ///    `DwmExtendFrameIntoClientArea` with `-1` margins.
  /// 2. We immediately reset the margins to `{0,0,0,0}` so
  ///    Mica only renders in the DWM-managed title bar, not
  ///    the Flutter client area.
  /// 3. Set title bar dark mode and accent color.
  static Future<void> _applyWindowsEffects() async {
    try {
      await acrylic.Window.initialize();

      // Enable Mica — this extends the DWM frame across the
      // entire window. We'll undo the extension next.
      await acrylic.Window.setEffect(
        effect: acrylic.WindowEffect.mica,
        dark: true, // Initial; theme_provider syncs on load
      );

      // Reset frame margins so Mica stays in the title bar.
      _resetFrameMargins();

      // Title bar dark mode — default to dark; theme_provider
      // will call setTitleBarDarkMode() after loading settings.
      _setDwmDarkMode(true);

      // Apply accent color since window starts focused.
      _applyAccentColorToTitleBar();

      AppLogger.instance.event(
        LogEvents.uiWindowEffectOk,
        fields: {'effect': LogValue.token('mica')},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiWindowEffectDegraded,
        fields: {
          'effect': LogValue.token('mica'),
          'fallback': LogValue.token('default_title_bar'),
        },
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Reset `DwmExtendFrameIntoClientArea` margins to zero so
  /// the Mica backdrop only covers the native title bar.
  static void _resetFrameMargins() {
    final hwnd = _getHwnd();
    if (hwnd == 0) return;

    final margins = calloc<win32.MARGINS>();
    try {
      // Try zero margins first
      margins.ref.cxLeftWidth = 0;
      margins.ref.cxRightWidth = 0;
      margins.ref.cyTopHeight = 0;
      margins.ref.cyBottomHeight = 0;
      final hr = win32.DwmExtendFrameIntoClientArea(hwnd, margins);
      if (win32.FAILED(hr)) {
        AppLogger.instance.event(
          LogEvents.uiWindowEffectDegraded,
          fields: {
            'effect': LogValue.token('frame_margins'),
            'resultCode': LogValue.number(hr),
          },
        );
      }
    } finally {
      calloc.free(margins);
    }
  }

  /// Set title bar dark mode via `DWMWA_USE_IMMERSIVE_DARK_MODE`.
  /// Called from [ThemeSettingsNotifier] when theme changes.
  static void setTitleBarDarkMode(bool isDark) {
    if (!Platform.isWindows) return;
    _setDwmDarkMode(isDark);
  }

  static void _setDwmDarkMode(bool isDark) {
    final hwnd = _getHwnd();
    if (hwnd == 0) return;

    final pvAttribute = calloc<win32.BOOL>();
    try {
      pvAttribute.value = isDark ? win32.TRUE : win32.FALSE;
      win32.DwmSetWindowAttribute(
        hwnd,
        win32.DWMWA_USE_IMMERSIVE_DARK_MODE,
        pvAttribute,
        sizeOf<win32.BOOL>(),
      );
    } finally {
      calloc.free(pvAttribute);
    }
  }

  /// Set the title bar accent color from a Flutter [Color].
  ///
  /// Converts the color to COLORREF format (`0x00BBGGRR`) and
  /// applies it via `DWMWA_CAPTION_COLOR`. Also stores the
  /// color so focus/blur handlers can re-apply it.
  static void setTitleBarColor(Color color) {
    if (!Platform.isWindows) return;
    _appAccentColor = color;
    _applyColorToTitleBar(_colorToColorRef(color));
  }

  /// Reset the title bar color to the system default (grey
  /// for unfocused). Public wrapper for blur handler.
  static void resetTitleBarToDefault() {
    if (!Platform.isWindows) return;
    _resetTitleBarColor();
  }

  /// Apply the app's accent color to the title bar.
  ///
  /// Uses the stored [_appAccentColor] if set, otherwise
  /// falls back to [AppColors.primary].
  static void _applyAccentColorToTitleBar() {
    final color = _appAccentColor ?? AppColors.primary;
    _applyColorToTitleBar(_colorToColorRef(color));
  }

  /// Convert a Flutter [Color] to Win32 COLORREF (`0x00BBGGRR`).
  static int _colorToColorRef(Color color) {
    final r = (color.r * 255.0).round().clamp(0, 255);
    final g = (color.g * 255.0).round().clamp(0, 255);
    final b = (color.b * 255.0).round().clamp(0, 255);
    return (b << 16) | (g << 8) | r;
  }

  /// Apply a COLORREF value to the title bar via DWM.
  static void _applyColorToTitleBar(int colorRef) {
    final hwnd = _getHwnd();
    if (hwnd == 0) return;

    final pvAttribute = calloc<Uint32>();
    try {
      pvAttribute.value = colorRef;
      win32.DwmSetWindowAttribute(
        hwnd,
        win32.DWMWA_CAPTION_COLOR,
        pvAttribute,
        sizeOf<Uint32>(),
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiWindowEffectDegraded,
        fields: {'effect': LogValue.token('caption_color_set')},
        error: e,
        localErrorDetail: true,
      );
    } finally {
      calloc.free(pvAttribute);
    }
  }

  /// Reset the title bar color to the system default (grey
  /// for unfocused). Uses `DWMWA_COLOR_DEFAULT = 0xFFFFFFFF`.
  static void _resetTitleBarColor() {
    final hwnd = _getHwnd();
    if (hwnd == 0) return;

    final pvAttribute = calloc<Uint32>();
    try {
      pvAttribute.value = 0xFFFFFFFF; // DWMWA_COLOR_DEFAULT
      win32.DwmSetWindowAttribute(
        hwnd,
        win32.DWMWA_CAPTION_COLOR,
        pvAttribute,
        sizeOf<Uint32>(),
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiWindowEffectDegraded,
        fields: {'effect': LogValue.token('caption_color_reset')},
        error: e,
        localErrorDetail: true,
      );
    } finally {
      calloc.free(pvAttribute);
    }
  }

  // ─── Window state persistence ────────────────────────────

  // A preference write at exit gets the shutdown marker clear's 1 s budget.
  static const _exitSaveBudget = Duration(seconds: 1);

  /// Save the window state on the way out; exit never waits longer than
  /// [_exitSaveBudget] for it.
  static Future<void> saveWindowStateBeforeExit() => awaitDesktopExitStep<void>(
    saveWindowState,
    phase: 'window_state_save',
    within: _exitSaveBudget,
    fallback: null,
  );

  /// Save current window state
  static Future<void> saveWindowState({
    @visibleForTesting PhysicalWindowBounds? physicalBounds,
  }) async {
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
      return;
    }

    try {
      final bounds = await windowManager.getBounds();
      final isMaximized = await windowManager.isMaximized();
      final physical = (physicalBounds ?? _platformPhysicalBounds())?.read();

      final state = {
        'x': bounds.left,
        'y': bounds.top,
        'width': bounds.width,
        'height': bounds.height,
        'isMaximized': isMaximized,
        if (physical != null)
          _physicalKey: {
            'x': physical.left,
            'y': physical.top,
            'width': physical.width,
            'height': physical.height,
          },
      };

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(state));
      AppLogger.instance.event(
        LogEvents.uiWindowStateTrace,
        fields: {
          'action': LogValue.token('save'),
          'maximized': LogValue.flag(isMaximized),
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiWindowStateDegraded,
        fields: {'action': LogValue.token('save')},
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Restore saved window state
  static Future<bool> _restoreWindowState({
    required Future<List<Display>> Function() getAllDisplays,
    required PhysicalWindowBounds? physicalBounds,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stateJson = prefs.getString(_key);

      if (stateJson == null) {
        AppLogger.instance.event(
          LogEvents.uiWindowStateTrace,
          fields: {'reason': LogValue.token('not_found')},
        );
        return false;
      }

      final state = jsonDecode(stateJson) as Map<String, dynamic>;
      final x = (state['x'] as num).toDouble();
      final y = (state['y'] as num).toDouble();
      final width = (state['width'] as num).toDouble();
      final height = (state['height'] as num).toDouble();
      final isMaximized = state['isMaximized'] as bool? ?? false;

      if (width < _minWidth || height < _minHeight) {
        AppLogger.instance.event(
          LogEvents.uiWindowStateDegraded,
          fields: {
            'reason': LogValue.token('size_too_small'),
            'fallback': LogValue.token('defaults'),
          },
        );
        return false;
      }

      // An entry saved by an older build has no physical rectangle; it goes
      // through the logical path and the next save adds one.
      final physicalState = physicalBounds == null
          ? null
          : state[_physicalKey] as Map<String, dynamic>?;
      final physical = physicalState == null
          ? null
          : Rect.fromLTWH(
              (physicalState['x'] as num).toDouble(),
              (physicalState['y'] as num).toDouble(),
              (physicalState['width'] as num).toDouble(),
              (physicalState['height'] as num).toDouble(),
            );

      final bounds = physical ?? Rect.fromLTWH(x, y, width, height);
      if (!isMaximized) {
        final workAreas = physical != null
            ? physicalBounds!.workAreas()
            : await _displayWorkAreas(getAllDisplays);
        if (workAreas != null && !_hasVisibleGrabArea(bounds, workAreas)) {
          AppLogger.instance.event(
            LogEvents.uiWindowStateDegraded,
            fields: {
              'action': LogValue.token('restore'),
              'reason': LogValue.token('bounds_offscreen'),
              'fallback': LogValue.token('defaults'),
            },
          );
          return false;
        }
      }

      if (physical != null) {
        physicalBounds!.apply(physical);
      } else {
        await windowManager.setBounds(bounds);
      }

      if (isMaximized) {
        await windowManager.maximize();
      }

      AppLogger.instance.event(
        LogEvents.uiWindowStateObserved,
        fields: {
          'action': LogValue.token('restore'),
          'width': LogValue.number(bounds.width.round()),
          'height': LogValue.number(bounds.height.round()),
          'x': LogValue.number(bounds.left.round()),
          'y': LogValue.number(bounds.top.round()),
          'maximized': LogValue.flag(isMaximized),
          'physical': LogValue.flag(physical != null),
        },
      );
      return true;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiWindowStateDegraded,
        fields: {'action': LogValue.token('restore')},
        error: e,
        localErrorDetail: true,
      );
      return false;
    }
  }

  /// Display work areas, or null when the lookup fails and the saved bounds
  /// are applied unchecked.
  static Future<List<Rect>?> _displayWorkAreas(
    Future<List<Display>> Function() getAllDisplays,
  ) async {
    final List<Display> displays;
    try {
      displays = await getAllDisplays();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiWindowStateDegraded,
        fields: {
          ...asyncReadFailureFields(error),
          'action': LogValue.token('restore'),
          'reason': LogValue.token('display_lookup_failed'),
          'fallback': LogValue.token('saved_bounds'),
        },
        error: error,
      );
      return null;
    }
    return [
      for (final display in displays)
        if (display.visiblePosition case final position?)
          if (display.visibleSize case final size?) position & size,
    ];
  }

  /// The default window rectangle for [workArea] in logical pixels: the
  /// default size limited to the work area but never below the minimum size,
  /// centred, with its left and top edges never outside the work area so the
  /// title bar stays reachable.
  @visibleForTesting
  static Rect defaultBoundsFor(Rect workArea) {
    final width = math.max(_minWidth, math.min(_defaultWidth, workArea.width));
    final height = math.max(
      _minHeight,
      math.min(_defaultHeight, workArea.height),
    );
    return Rect.fromLTWH(
      math.max(workArea.left, workArea.left + (workArea.width - width) / 2),
      math.max(workArea.top, workArea.top + (workArea.height - height) / 2),
      width,
      height,
    );
  }

  /// Applies [defaultBoundsFor] the work area of the display under the
  /// cursor, else the primary display: the display the plugin's own centring
  /// chooses. Without a work area the plugin centres the window as before.
  static Future<void> _applyDefaultBounds({
    required Future<List<Display>> Function() getAllDisplays,
    required Future<Display> Function() getPrimaryDisplay,
    required Future<Offset> Function() getCursorScreenPoint,
  }) async {
    final Rect? workArea;
    try {
      final displays = await getAllDisplays();
      final cursor = await getCursorScreenPoint();
      final display =
          displays.where((display) {
            final position = display.visiblePosition;
            return position != null &&
                (position & display.size).contains(cursor);
          }).firstOrNull ??
          await getPrimaryDisplay();
      workArea = switch ((display.visiblePosition, display.visibleSize)) {
        (final position?, final size?) => position & size,
        _ => null,
      };
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiWindowStateDegraded,
        fields: {
          ...asyncReadFailureFields(error),
          'action': LogValue.token('default_bounds'),
          'reason': LogValue.token('display_lookup_failed'),
          'fallback': LogValue.token('plugin_center'),
        },
        error: error,
      );
      await windowManager.center();
      return;
    }
    if (workArea == null) {
      AppLogger.instance.event(
        LogEvents.uiWindowStateDegraded,
        fields: {
          'action': LogValue.token('default_bounds'),
          'reason': LogValue.token('work_area_missing'),
          'fallback': LogValue.token('plugin_center'),
        },
      );
      await windowManager.center();
      return;
    }
    await windowManager.setBounds(defaultBoundsFor(workArea));
  }

  static bool _hasVisibleGrabArea(Rect bounds, List<Rect> workAreas) {
    final grabArea = Rect.fromLTWH(
      bounds.left,
      bounds.top,
      bounds.width,
      _minimumVisibleGrabMargin,
    );
    return workAreas.any((workArea) {
      final visible = grabArea.intersect(workArea);
      return visible.width >= _minimumVisibleGrabMargin &&
          visible.height >= _minimumVisibleGrabMargin;
    });
  }

  /// Add listener to save state on window events
  static void addListener(WindowListener listener) {
    windowManager.addListener(listener);
  }
}

/// Listener to handle window close events, save state,
/// and manage title bar accent color on focus/blur.
///
/// [SystemTrayService] is injected because both this listener and the
/// tray service participate in the close path; passing it explicitly
/// avoids a hidden lookup back into a global singleton.
class WindowStateListener extends WindowListener {
  WindowStateListener({
    required this.systemTrayService,
    this.exitGuard,
    @visibleForTesting AskToQuit? askToQuit,
    @visibleForTesting void Function(int)? exitProcess,
  }) : _askToQuit = askToQuit,
       _exitProcess = exitProcess;

  final void Function(int)? _exitProcess;
  final AskToQuit? _askToQuit;

  final SystemTrayService systemTrayService;

  /// Running work the user is asked about before the window close exits.
  final DesktopExitGuard? exitGuard;

  // Covers the two 2 s Linux tray-host checks inside the close request.
  static const _closeRequestBudget = Duration(seconds: 5);

  @override
  Future<void> onWindowClose() async {
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.uiWindowCloseStarted);

    final tray = systemTrayService;
    if (!tray.minimizeToTray || tray.isQuitting) {
      if (!tray.isQuitting && !await _confirmExit()) return;
      AppLogger.instance.event(
        LogEvents.uiWindowCloseObserved,
        fields: {
          'result': LogValue.token('fast_path_exit'),
          'minimizeToTray': LogValue.flag(tray.minimizeToTray),
          'quitting': LogValue.flag(tray.isQuitting),
        },
      );
      // A running tray quit owns the window-state save, so the close skips
      // it. The close still waits for the quit's owned work, such as speech
      // cleanup; prepareToExit runs once, so the close joins the deadline the
      // quit already started rather than a second one. It never waits for the
      // quit's later steps.
      if (!tray.isQuitting) {
        await WindowStateService.saveWindowStateBeforeExit();
      }
      return _exitAfterPreparation(0);
    }

    try {
      await WindowStateService.saveWindowStateBeforeExit();
      AppLogger.instance.event(
        LogEvents.uiWindowCloseTrace,
        fields: {
          'phase': LogValue.token('state_save'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );

      // A close request that never answers ends in exit: hiding is only safe
      // once a working restore control is confirmed.
      final shouldHideToTray = await awaitDesktopExitStep<bool>(
        tray.handleCloseRequest,
        phase: 'close_request',
        within: _closeRequestBudget,
        fallback: false,
      );
      AppLogger.instance.event(
        LogEvents.uiWindowCloseTrace,
        fields: {
          'phase': LogValue.token('close_request'),
          'hideToTray': LogValue.flag(shouldHideToTray),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );

      if (shouldHideToTray) {
        AppLogger.instance.event(
          LogEvents.uiWindowCloseObserved,
          fields: {
            'result': LogValue.token('hidden_to_tray'),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        return;
      }

      if (!tray.isQuitting && !await _confirmExit()) return;
      AppLogger.instance.event(
        LogEvents.uiWindowCloseObserved,
        fields: {
          'result': LogValue.token('normal_exit'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      await _exitAfterPreparation(0);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiWindowCloseFailed,
        fields: {'elapsedMs': LogValue.elapsed(stopwatch.elapsed)},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      await _exitAfterPreparation(1);
    }
  }

  Future<bool> _confirmExit() => confirmDesktopExit(
    exitGuard,
    trayAvailable: systemTrayService.canKeepWorkingInTray,
    showWindow: systemTrayService.showWindow,
    askToQuit: _askToQuit,
  );

  Future<void> _exitAfterPreparation(int exitCode) async {
    await systemTrayService.prepareToExit();
    await SentryService.flushAndExit(exitCode, _exitProcess);
  }

  @override
  void onWindowResized() =>
      runWithErrorSource('window_callback', WindowStateService.saveWindowState);

  @override
  void onWindowMoved() =>
      runWithErrorSource('window_callback', WindowStateService.saveWindowState);

  @override
  void onWindowFocus() {
    WindowStateService._isFocused = true;
    // Apply accent color when window gains focus
    if (Platform.isWindows) {
      WindowStateService._applyAccentColorToTitleBar();
    }
  }

  @override
  void onWindowBlur() {
    WindowStateService._isFocused = false;
    // Reset to default grey when window loses focus
    if (Platform.isWindows) {
      WindowStateService._resetTitleBarColor();
    }
  }
}
