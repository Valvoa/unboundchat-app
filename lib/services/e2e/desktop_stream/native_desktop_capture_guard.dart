// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../features/desktop_takeover/domain/desktop_viewer.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../protocol/protocol.dart' show hex, randomBytes;

/// Each route owns its protection until the retiring platform view is gone.
final class NativeDesktopCaptureGuard implements DesktopCaptureGuard {
  NativeDesktopCaptureGuard();
  static const _channel = MethodChannel(
    'com.marko.unboundchat/desktop_capture',
  );
  final _owner = hex(randomBytes(16));
  bool _requested = false;

  @override
  Future<bool> protect() async {
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token('capture_protect')},
    );
    try {
      if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
        throw StateError('desktop_capture_unsupported');
      }
      _requested = true;
      final allowed = await bounded(
        _channel.invokeMethod<bool>('protect', {'owner': _owner}),
        within: const Duration(seconds: 10),
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
      );
      if (allowed != true) throw StateError('desktop_capture_blocked');
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationOk,
        releaseVisible: true,
        fields: {'operation': LogValue.token('capture_protect')},
      );
      return true;
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.agentDesktopOperationTimedOut
            : LogEvents.agentDesktopAdmissionBlocked,
        error: error,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token('capture_protect'),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.desktopOperationTimedOut
                : AppErrorCode.desktopAdmissionBlocked,
          ),
        },
      );
      if (error is TimeoutException) rethrow;
      return false;
    }
  }

  @override
  Future<void> release() async {
    if (!_requested) return;
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token('capture_release')},
    );
    try {
      final released = await bounded(
        _channel.invokeMethod<bool>('release', {'owner': _owner}),
        within: const Duration(seconds: 10),
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
      );
      if (released != true) {
        throw StateError('desktop_capture_blocked');
      }
      _requested = false;
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationOk,
        releaseVisible: true,
        fields: {'operation': LogValue.token('capture_release')},
      );
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.agentDesktopOperationTimedOut
            : LogEvents.agentDesktopOperationFailed,
        error: error,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token('capture_release'),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.desktopOperationTimedOut
                : AppErrorCode.desktopOperationFailed,
          ),
        },
      );
      rethrow;
    }
  }
}
