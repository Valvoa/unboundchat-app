// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_partition_controller.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show File, Platform;

import 'package:app_links/app_links.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart'
    show
        GetCurrentPackageFullName,
        APPMODEL_ERROR_NO_PACKAGE,
        ERROR_INSUFFICIENT_BUFFER,
        WindowsException;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:win32_registry/win32_registry.dart';

import 'owned_auth_callbacks.dart';
import '../analytics/analytics_service.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnostics.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_supabase_auth_storage.dart';
import '../sync/sync_auth_service.dart';
import '../sync/sync_providers.dart';

/// Native protocol entrypoint for the app-wide owned callback dispatcher
class DeepLinkService {
  static String get _scheme => BackendBuildProfile.selected.authScheme;
  static const String _callbackPath = 'auth-callback';

  /// Web-hosted redirect page URL (for OAuth to redirect to, which then redirects to deep link)
  /// This page shows "Success!" and auto-closes the browser tab.
  /// Set to null to use direct deep link (browser tab stays open).
  ///
  /// Currently null because the app uses direct deep links via the unboundchat:// scheme.
  /// To use a web redirect (for better UX with auto-closing browser tabs), host
  /// a simple redirect page and set this to its URL.
  static const String? _webRedirectUrl = null;

  /// The full callback URL for OAuth redirects
  /// Uses web redirect page if configured, otherwise direct deep link
  static String get authCallbackUrl =>
      _webRedirectUrl ?? '$_scheme://$_callbackPath';

  /// Direct deep link URL (used by the web redirect page)
  static String get deepLinkUrl => '$_scheme://$_callbackPath';

  /// Matches the production allow-list and the web page's explicit app handoff.
  static String get passwordResetCallbackUrl =>
      BackendBuildProfile.selected.passwordResetCallbackUrl;

  DeepLinkService({
    Future<Uri?> Function()? initialLink,
    Stream<Uri>? incomingLinks,
    Future<void> Function()? registerScheme,
    @visibleForTesting bool? isWindows,
    @visibleForTesting bool Function()? hasWindowsPackageIdentity,
    @visibleForTesting
    String? Function(String keyPath)? readWindowsSchemeCommand,
    @visibleForTesting void Function(String keyPath)? deleteWindowsSchemeKey,
    @visibleForTesting bool Function(String path)? windowsFileExists,
  }) : _initialLink = initialLink,
       _incomingLinks = incomingLinks,
       _registerScheme = registerScheme,
       _isWindows = isWindows ?? Platform.isWindows,
       _hasWindowsPackageIdentity =
           hasWindowsPackageIdentity ?? windowsPackageIdentity,
       _readWindowsSchemeCommand =
           readWindowsSchemeCommand ?? _readSchemeCommandFromRegistry,
       _deleteWindowsSchemeKey =
           deleteWindowsSchemeKey ?? _deleteSchemeKeyFromRegistry,
       _windowsFileExists = windowsFileExists ?? _fileExists;

  final Future<Uri?> Function()? _initialLink;
  final Stream<Uri>? _incomingLinks;
  final Future<void> Function()? _registerScheme;
  final bool _isWindows;
  final bool Function() _hasWindowsPackageIdentity;
  final String? Function(String keyPath) _readWindowsSchemeCommand;
  final void Function(String keyPath) _deleteWindowsSchemeKey;
  final bool Function(String path) _windowsFileExists;

  /// Default value of `HKCU\<keyPath>\shell\open\command`, null when absent.
  static String? _readSchemeCommandFromRegistry(String keyPath) {
    // An injected Windows flag on another host has no registry to read.
    if (!Platform.isWindows) return null;
    final user = Registry.currentUser;
    try {
      return switch (user.getValue(
        '',
        path: '$keyPath\\shell\\open\\command',
      )) {
        StringValue(:final value) ||
        UnexpandedStringValue(:final value) => value,
        _ => null,
      };
    } finally {
      user.close();
    }
  }

  static void _deleteSchemeKeyFromRegistry(String keyPath) {
    final user = Registry.currentUser;
    try {
      user.deleteKey(keyPath, recursive: true);
    } finally {
      user.close();
    }
  }

  static bool _fileExists(String path) => File(path).existsSync();

  /// Probe identity, not the versioned executable path or install directory.
  /// Unknown results refuse registry writes; a packaged protocol is manifest-owned.
  @visibleForTesting
  static bool windowsPackageIdentity({
    int Function(Pointer<Uint32>, Pointer<Utf16>)? query,
  }) {
    final length = calloc<Uint32>();
    try {
      final status = (query ?? GetCurrentPackageFullName)(length, nullptr);
      if (status == APPMODEL_ERROR_NO_PACKAGE) return false;
      if (status == ERROR_INSUFFICIENT_BUFFER && length.value > 0) return true;
      throw WindowsException(status);
    } finally {
      calloc.free(length);
    }
  }

  OwnedAuthCallbacks? _callbacks;
  Future<void>? _initialization;
  bool _disposed = false;

  /// The single owner shared with auth services, independent of their rebuilds.
  OwnedAuthCallbacks? get ownedAuthCallbacks => _callbacks;

  /// Observe before SDK auth restoration; listen for URIs after partition startup.
  void configureAuthCallbacks(
    OwnedAuthCallbacks callbacks, {
    Stream<AuthState>? authEvents,
  }) {
    if (_callbacks != null || _initialization != null || _disposed) {
      throw StateError('Auth callbacks are already configured or unavailable');
    }
    _callbacks = callbacks;
    _authSubscription = authEvents?.listen(
      (state) {
        final pending = _retireRecoveryForAuthEvent(state);
        _authRetirements.add(pending);
        unawaited(pending.whenComplete(() => _authRetirements.remove(pending)));
      },
      onError: (Object error, StackTrace stackTrace) {
        // SDK restoration/refresh errors arrive even without a native URI.
        // GoTrue keeps the session and retries a transient refresh failure,
        // so it is degraded or timed out, never a session failure. This
        // listener predates SyncAuthService's subscription and the stream
        // replays only its newest item, so it always leaves its own row.
        final diagnostic = FailureDiagnostic.authentication(error);
        if (diagnostic.outcome == LogOutcome.degraded ||
            diagnostic.outcome == LogOutcome.timedOut) {
          AppLogger.instance.event(
            diagnostic.authenticationEvent,
            fields: {
              ...diagnostic.fields,
              'phase': LogValue.token('auth_stream'),
            },
            // It replaces an error row that every log setting kept.
            releaseVisible: true,
          );
          return;
        }
        AppLogger.instance.event(
          LogEvents.syncAuthSessionFailed,
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.syncAuthListenerFailed,
            ),
            'phase': LogValue.token('auth_stream'),
          },
        );
      },
    );
  }

  StreamSubscription<AuthState>? _authSubscription;
  final _authRetirements = <Future<void>>{};

  Future<void> _retireRecoveryForAuthEvent(AuthState state) async {
    if (_disposed ||
        !const {
          AuthChangeEvent.tokenRefreshed,
          AuthChangeEvent.signedOut,
          AuthChangeEvent.signedIn,
        }.contains(state.event)) {
      return;
    }
    try {
      // The exact ready owner is fenced synchronously, before any cleanup wait.
      // Initial-session replay and the expected recovery event preserve proof.
      await _callbacks?.invalidateRecoveryAuthority();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiDeepLinkReceiveFailed,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.deepLinkReceiveFailed,
          ),
          'phase': LogValue.token('recovery_retirement'),
        },
      );
    }
  }

  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSubscription;

  /// Stream of incoming deep link URIs
  Stream<Uri> get uriLinkStream => _incomingLinks ?? _appLinks.uriLinkStream;

  /// Subscribe before reading a cold link; callback outcomes contain no URI.
  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    if (kIsWeb || _disposed) return;
    try {
      final callbacks = _callbacks;
      if (callbacks == null) {
        throw StateError('Owned auth callback dispatcher is unavailable');
      }
      await callbacks.recover();
      if (_disposed) return;
      _linkSubscription = uriLinkStream.listen(
        (uri) => unawaited(_observe(uri, 'stream')),
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiDeepLinkReceiveFailed,
            fields: {
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.deepLinkReceiveFailed,
              ),
              'phase': LogValue.token('native_stream'),
            },
          );
        },
      );
      final register = _registerScheme;
      if (_isWindows) {
        await _registerWindowsUrlScheme();
      } else if (register != null) {
        await register();
      }
      final initial =
          await (_initialLink?.call() ?? _appLinks.getInitialLink());
      if (initial != null && !_disposed) await _observe(initial, 'initial');
      if (!_disposed) {
        AppLogger.instance.event(LogEvents.uiDeepLinkInitializationOk);
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiDeepLinkInitializationFailed,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.deepLinkInitializationFailed,
          ),
          'phase': LogValue.token('initialize'),
        },
      );
      rethrow;
    }
  }

  Future<void> _observe(Uri uri, String source) async {
    if (_disposed) return;
    AppLogger.instance.event(
      LogEvents.uiDeepLinkObserved,
      fields: {'source': LogValue.token(source)},
    );
    try {
      await _callbacks?.observe(uri);
    } catch (error) {
      // Never forward native/SDK exception payloads that may embed credentials.
      AppLogger.instance.event(
        LogEvents.uiDeepLinkReceiveFailed,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.deepLinkReceiveFailed,
          ),
          'phase': LogValue.token('callback_dispatch'),
        },
      );
    }
  }

  /// Register custom URL scheme on Windows
  Future<void> _registerWindowsUrlScheme() async {
    var phase = 'package_identity';
    try {
      final packaged = _hasWindowsPackageIdentity();
      if (packaged) {
        phase = 'stale_runtime_key';
        final staleRuntimeKey = _removeStaleRuntimeSchemeKey();
        AppLogger.instance.event(
          LogEvents.uiDeepLinkSchemeRegistrationOk,
          fields: {
            'phase': LogValue.token('manifest_owned'),
            'packaged': LogValue.flag(true),
            'runtimeRegistration': LogValue.flag(false),
            'staleRuntimeKey': LogValue.token(staleRuntimeKey),
          },
        );
        return;
      }
      phase = 'runtime_registration';
      final register = _registerScheme;
      if (register != null) {
        await register();
      } else {
        final appPath = Platform.resolvedExecutable;
        final protocolRegKey = 'Software\\Classes\\$_scheme';

        // Create the protocol key
        final regKey = Registry.currentUser.createKey(protocolRegKey);

        // Mark it as a URL protocol
        regKey.createValue(const RegistryValue.string('URL Protocol', ''));

        // Set default value (protocol description)
        regKey.createValue(
          const RegistryValue.string('', 'UnboundChat Protocol'),
        );

        // Create shell\open\command key with app path
        final commandKey = regKey.createKey('shell\\open\\command');
        commandKey.createValue(RegistryValue.string('', '"$appPath" "%1"'));
      }
      AppLogger.instance.event(
        LogEvents.uiDeepLinkSchemeRegistrationOk,
        fields: {
          'phase': LogValue.token(phase),
          'packaged': LogValue.flag(false),
          'runtimeRegistration': LogValue.flag(true),
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiDeepLinkSchemeRegistrationFailed,
        fields: {
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.deepLinkInitializationFailed,
          ),
          'phase': LogValue.token(phase),
        },
      );
    }
  }

  /// Store builds before 1.5.226 registered the scheme at runtime with a
  /// versioned `WindowsApps` path. Remove that per-user key only when its
  /// executable is gone, so it cannot shadow the manifest protocol activation.
  String _removeStaleRuntimeSchemeKey() {
    final keyPath = 'Software\\Classes\\$_scheme';
    final command = _readWindowsSchemeCommand(keyPath);
    if (command == null) return 'absent';
    // The old runtime write was exactly `"<path>" "%1"`.
    final closingQuote = command.startsWith('"') ? command.indexOf('"', 1) : -1;
    if (closingQuote < 2) return 'kept';
    final path = command.substring(1, closingQuote);
    if (!path.toLowerCase().contains('\\windowsapps\\')) return 'kept';
    if (_windowsFileExists(path)) return 'kept';
    _deleteWindowsSchemeKey(keyPath);
    return 'removed';
  }

  /// Check if running on desktop platform
  static bool get isDesktopPlatform {
    if (kIsWeb) return false;
    return Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  }

  /// Dispose resources
  Future<void> dispose() async {
    _disposed = true;
    final callbackRetirement = _callbacks?.dispose();
    await _authSubscription?.cancel();
    _authSubscription = null;
    await _linkSubscription?.cancel();
    _linkSubscription = null;
    await callbackRetirement;
    await Future.wait<void>(List.of(_authRetirements));
    // getInitialLink/protocol registration are actual effects too. A canceled
    // startup cannot revive a dispatcher after its owner has retired.
    await _initialization;
  }
}

/// App-wide native callback owner, including mobile password-recovery links.
/// Provider retirement fences callbacks and joins their actual effect lifetime.
final deepLinkServiceProvider = Provider<DeepLinkService>((ref) {
  final service = DeepLinkService();
  ref.onDispose(service.dispose);
  return service;
});

/// Observes actual auth events before SDK restoration or partition startup.
/// URI admission is deferred until [initializeOwnedAuthCallbacks].
Future<void> bootstrapOwnedAuthCallbacks(
  ProviderContainer container,
  AnalyticsService analytics,
) {
  final service = container.read(deepLinkServiceProvider);
  var ownsConfigurationAttempt = false;
  return analytics.bootstrapAuth(
    onAuthReady: (client, storage) {
      if (service.ownedAuthCallbacks != null) {
        throw SecureAuthBootstrapFailure(
          SecureAuthBootstrapFailureReason.lateObserver,
        );
      }
      ownsConfigurationAttempt = true;
      configureOwnedAuthCallbacks(container, client, storage);
    },
    onAuthFailure: () async {
      // This only retires the owner installed by this attempt. A failure before
      // configuration cannot dispose another app-wide callback owner.
      if (ownsConfigurationAttempt) await service.dispose();
    },
  );
}

@visibleForTesting
void configureOwnedAuthCallbacks(
  ProviderContainer container,
  SupabaseClient client,
  SecureSupabaseAuthStorage storage,
) {
  final service = container.read(deepLinkServiceProvider);
  final callbacks = OwnedAuthCallbacks(
    storage: storage,
    currentUserId: () => container
        .read(localDataPartitionControllerProvider)
        .activeIdentity
        .userId,
    clock: storage.authCallbackNow,
    currentSessionDigest: () {
      final session = client.auth.currentSession;
      return session == null
          ? null
          : sha256
                .convert(utf8.encode(jsonEncode(session.toJson())))
                .toString();
    },
    hasRecoveryAdoptionProof: (userId) {
      final partition = container.read(localDataPartitionControllerProvider);
      return partition.isReady &&
          partition.activeIdentity.userId == userId &&
          client.auth.currentSession?.user.id == userId;
    },
    coldRecoveryHandler: (intent, code) => container
        .read(syncAuthProvider)
        .handleOwnedPasswordRecovery(intent, code),
  );
  service.configureAuthCallbacks(
    callbacks,
    authEvents: client.auth.onAuthStateChange,
  );
}

/// The restored partition is ready; now recover intent and admit native URIs.
Future<void> initializeOwnedAuthCallbacks(ProviderContainer container) async {
  final service = container.read(deepLinkServiceProvider);
  if (service.ownedAuthCallbacks != null) await service.initialize();
}
