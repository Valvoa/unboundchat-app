// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import '../../../core/async/bounded.dart';
import 'package:local_auth/local_auth.dart';
import '../../../l10n/app_localizations.dart';
import '../../../features/e2e/data/e2e_runtime_provider.dart';
import '../../../services/e2e/desktop_stream/desktop_session.dart';
import '../../../services/e2e/desktop_stream/native_desktop_capture_guard.dart';
import 'deferred_desktop_viewer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/security/app_lock_service.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../core/errors/exceptions.dart';
import '../domain/desktop_viewer.dart';

/// Live-lane integration supplies a fresh, target-bound controller. The callback
/// must recheck the decrypted help request, expiry and current view permission.
typedef DesktopViewerFactory =
    DesktopViewer Function(DesktopHelpTarget target, bool Function() unlocked);

final desktopViewerFactoryProvider = Provider<DesktopViewerFactory?>(
  (ref) =>
      (target, unlocked) => DeferredDesktopViewer(() async {
        final runtime = await ref.read(hermesE2eRuntimeProvider.future);
        if (!ref.mounted || !unlocked()) throw StateError('desktop_retired');
        final port = await runtime.desktopPort(
          target.binding,
          authenticate: () async {
            final locale = basicLocaleListResolution([
              WidgetsBinding.instance.platformDispatcher.locale,
            ], AppLocalizations.supportedLocales);
            final l10n = lookupAppLocalizations(locale);
            final approved = await LocalAuthentication().authenticate(
              localizedReason: l10n.appLockAuthenticationReason,
              biometricOnly: true,
              persistAcrossBackgrounding: false,
            );
            if (!approved) return false;
            await bounded(
              () async {
                while (WidgetsBinding.instance.lifecycleState !=
                    AppLifecycleState.resumed) {
                  if (!ref.mounted || !unlocked()) {
                    throw StateError('desktop_retired');
                  }
                  await Future<void>.delayed(const Duration(milliseconds: 10));
                }
              }(),
              within: const Duration(seconds: 5),
              onTimeout: LogEvents.agentDesktopOperationTimedOut,
            );
            return ref.mounted && unlocked();
          },
        );
        if (!ref.mounted || !unlocked()) throw StateError('desktop_retired');
        return DesktopSession(
          target: target,
          port: port,
          phone: port.phone,
          sign: (bytes) async => (await port.keys.sign(bytes)).bytes,
          captureGuard: NativeDesktopCaptureGuard(),
          isUnlocked: unlocked,
        );
      }),
);

/// App lock is checked at every exchange and clears mounted pixels immediately.
final desktopViewerProvider = Provider.autoDispose
    .family<DesktopViewer?, DesktopHelpTarget>((ref, target) {
      final available = desktopViewerAvailableOn(defaultTargetPlatform);
      final factory = available
          ? ref.watch(desktopViewerFactoryProvider)
          : null;
      if (factory == null) {
        AppLogger.instance.event(
          LogEvents.agentDesktopAdmissionBlocked,
          error: StateError('desktop_unavailable'),
          releaseVisible: true,
          fields: {
            'errorCode': LogValue.errorCode(
              AppErrorCode.desktopAdmissionBlocked,
            ),
            'reason': LogValue.token(
              available ? 'live_lane_unavailable' : 'viewer_unavailable',
            ),
          },
        );
        return null;
      }
      bool unlocked() {
        return !ref.read(isAppLockedProvider);
      }

      try {
        final viewer = factory(target, unlocked);
        if (!unlocked()) viewer.suspend(locked: true);
        ref.listen(isAppLockedProvider, (_, locked) {
          // Unlock permits an explicit Retry; it must never restore live pixels
          // or control from the retired surface automatically.
          viewer.suspend(locked: locked);
        });
        ref.onDispose(viewer.dispose);
        return viewer;
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.agentDesktopOperationFailed,
          releaseVisible: true,
          error: error,
          fields: {
            'operation': LogValue.token('viewer_factory'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.desktopAdmissionBlocked,
            ),
          },
        );
        return null;
      }
    });
