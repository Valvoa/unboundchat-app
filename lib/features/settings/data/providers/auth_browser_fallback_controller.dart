// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/auth/sync_sign_in_service.dart';
import 'settings_sync_controller.dart';

/// Results the fallback panel can act on.
enum SettingsBrowserCopyResult { copied, failed, notLive }

typedef SettingsBrowserFallbackAction = ({
  bool unconfirmed,
  Future<SettingsBrowserCopyResult> Function() copyPendingSignInLink,
});

/// Connects one screen's Google sign-in to the service's scoped actions.
final class AuthBrowserFallbackController {
  AuthBrowserFallbackController({
    required void Function(SettingsBrowserFallbackAction) onFallback,
    required void Function() onBrowserOpened,
    required void Function() onCallbackSelected,
    required void Function() onCallbackDeadline,
  }) : _request = AuthBrowserFallbackRequest(
         onFallback: (action) => onFallback((
           unconfirmed: action.unconfirmed,
           copyPendingSignInLink: () async => switch (await action
               .copyPendingSignInLink()) {
             AuthBrowserCopyResult.copied => SettingsBrowserCopyResult.copied,
             AuthBrowserCopyResult.failed => SettingsBrowserCopyResult.failed,
             AuthBrowserCopyResult.notLive => SettingsBrowserCopyResult.notLive,
           },
         )),
         onBrowserOpened: onBrowserOpened,
         onCallbackSelected: onCallbackSelected,
         onCallbackDeadline: onCallbackDeadline,
         writeClipboard: _writeClipboard,
       );

  final AuthBrowserFallbackRequest _request;

  Future<SettingsSyncAuthResult> signIn(SettingsSyncController settings) =>
      _request.run(settings.signInWithGoogle);

  void cancel() => _request.close();

  static Future<bool> _writeClipboard(
    ClipboardData data,
    int operationId,
  ) async {
    final clock = Stopwatch()..start();
    try {
      await Clipboard.setData(data);
      AppLogger.instance.event(
        LogEvents.authBrowserFallbackCopyOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
          'fallbackCopied': LogValue.flag(true),
        },
      );
      return true;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.authBrowserFallbackCopyFailed,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
          'fallbackCopied': LogValue.flag(false),
          'errorCode': LogValue.errorCode(AppErrorCode.clipboardWriteFailed),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return false;
    }
  }
}
