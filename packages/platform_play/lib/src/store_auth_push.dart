// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart' as google;
import 'package:platform_api/platform_api.dart';
import 'package:purchases_flutter/purchases_flutter.dart' as billing;

import 'google_sign_in.dart';

bool get _android => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
bool get _store =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS);

Future<PlatformResult<T>> _result<T>(Future<T> Function() action) async {
  try {
    return PlatformResult.ok(await action());
  } on TimeoutException {
    return PlatformResult.withStatus(PlatformStatus.timedOut);
  } on MissingPluginException {
    return PlatformResult.withStatus(PlatformStatus.unavailable);
  } on google.GoogleSignInException catch (error) {
    return PlatformResult.withStatus(
      error.code == google.GoogleSignInExceptionCode.canceled
          ? PlatformStatus.cancelled
          : PlatformStatus.failed,
    );
  } on PlatformException catch (error) {
    return PlatformResult.withStatus(
      billing.PurchasesErrorHelper.getErrorCode(error) ==
              billing.PurchasesErrorCode.purchaseCancelledError
          ? PlatformStatus.cancelled
          : PlatformStatus.failed,
    );
  }
}

/// Store adapter. Existing account orchestration remains the host's job.
final class PlayPurchases implements PurchasesPort, EntitlementPort {
  /// Creates an inert adapter; billing configuration is explicit.
  PlayPurchases();

  final Map<String, billing.Package> _catalog = {};
  String? _accountId;
  int _revision = 0;
  Future<void> _pending = Future.value();

  // A result fence cannot undo a store side effect. Join the prior operation
  // before switching the SDK account, even when the host has already departed.
  Future<PlatformResult<T>> _serialize<T>(
    Future<PlatformResult<T>> Function() action,
  ) async {
    final predecessor = _pending;
    final release = Completer<void>();
    _pending = release.future;
    try {
      await predecessor;
      return await action();
    } finally {
      release.complete();
    }
  }

  @override
  bool get supported => _store;

  @override
  Future<PlatformResult<void>> initialize({
    required String apiKey,
    required String accountId,
  }) async {
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    _accountId = null;
    _catalog.clear();
    final revision = ++_revision;
    return _serialize(() async {
      if (revision != _revision) {
        return const PlatformResult.withStatus(PlatformStatus.unavailable);
      }
      final result = await _result<void>(() async {
        if (await billing.Purchases.isConfigured) {
          await billing.Purchases.logIn(accountId);
        } else {
          await billing.Purchases.configure(
            billing.PurchasesConfiguration(apiKey)..appUserID = accountId,
          );
        }
        if (revision == _revision) _accountId = accountId;
      });
      return revision == _revision
          ? result
          : const PlatformResult.withStatus(PlatformStatus.unavailable);
    });
  }

  Future<PlatformResult<T>> _owned<T>(Future<T> Function() action) async {
    if (!supported) {
      return PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    if (_accountId == null) {
      return PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    final revision = _revision;
    return _serialize(() async {
      if (revision != _revision) {
        return PlatformResult.withStatus(PlatformStatus.unavailable);
      }
      final result = await _result(action);
      return revision == _revision
          ? result
          : PlatformResult.withStatus(PlatformStatus.unavailable);
    });
  }

  @override
  Future<PlatformResult<List<PurchaseProduct>>> catalog() => _owned(() async {
    final revision = _revision;
    final offering = (await billing.Purchases.getOfferings()).current;
    if (revision != _revision) return [];
    _catalog.clear();
    for (final package in offering?.availablePackages ?? <billing.Package>[]) {
      _catalog[package.identifier] = package;
    }
    return _catalog.entries
        .map(
          (entry) => PurchaseProduct(
            id: entry.key,
            title: entry.value.storeProduct.title,
            price: entry.value.storeProduct.priceString,
          ),
        )
        .toList(growable: false);
  });

  @override
  Future<PlatformResult<EntitlementSnapshot>> purchase(String productId) {
    final package = _catalog[productId];
    if (package == null) {
      return Future.value(
        PlatformResult.withStatus(
          supported ? PlatformStatus.unavailable : PlatformStatus.unsupported,
        ),
      );
    }
    return _owned(
      () async => _entitlements(
        (await billing.Purchases.purchase(
          billing.PurchaseParams.package(package),
        )).customerInfo,
      ),
    );
  }

  @override
  Future<PlatformResult<EntitlementSnapshot>> restore() => _owned(
    () async => _entitlements(await billing.Purchases.restorePurchases()),
  );

  @override
  Future<PlatformResult<EntitlementSnapshot>> current() => _owned(
    () async => _entitlements(await billing.Purchases.getCustomerInfo()),
  );

  @override
  Future<PlatformResult<void>> disconnect() {
    _revision++;
    _accountId = null;
    _catalog.clear();
    if (!supported) {
      return Future.value(
        const PlatformResult.withStatus(PlatformStatus.unsupported),
      );
    }
    return _serialize(
      () => _result(() async {
        if (await billing.Purchases.isConfigured) {
          await billing.Purchases.logOut();
        }
      }),
    );
  }
}

EntitlementSnapshot _entitlements(billing.CustomerInfo info) =>
    EntitlementSnapshot(info.entitlements.active.keys);

/// Android Play update commands carrying only the native lease and operation ID.
final class PlayUpdates implements LeasedUpdatePort {
  static const _channel = MethodChannel('com.marko.unboundchat/play_update');

  @override
  bool get supported => _android;

  @override
  Future<PlatformResult<StoreUpdate>> check() =>
      _command('check', null, (value) {
        final info = value!;
        return StoreUpdate(
          available: info['available'] as bool,
          flexibleAllowed: info['flexibleAllowed'] as bool,
          immediateAllowed: info['immediateAllowed'] as bool,
          downloaded: info['downloaded'] as bool,
          versionCode: info['versionCode'] as int?,
          priority: info['priority'] as int,
          inProgress: info['inProgress'] as bool,
          availabilityKnown: info['availabilityKnown'] as bool,
          operationStatusKnown: info['operationStatusKnown'] as bool? ?? true,
          lease: info['lease'] as String?,
          operation: _operation(info['operation'] as Map<Object?, Object?>?),
        );
      });

  @override
  Future<PlatformResult<StoreUpdateOperation>> launch(
    String lease, {
    required bool immediate,
  }) => _command('launch', {
    'lease': lease,
    'immediate': immediate,
  }, (value) => _operation(value)!);

  @override
  Future<PlatformResult<StoreUpdateReconciliation>> reconcile({
    String? continuation,
  }) => _command('reconcile', {'operation': continuation}, (value) {
    final reply = value as Map<Object?, Object?>;
    return StoreUpdateReconciliation(
      status: PlatformStatus.values.byName(reply['status'] as String),
      operation: _operation(reply['operation'] as Map<Object?, Object?>?),
    );
  });

  @override
  Future<PlatformResult<StoreUpdateOperation>> restart(String operation) =>
      _command('restart', {
        'operation': operation,
      }, (value) => _operation(value)!);

  @override
  Future<PlatformResult<StoreUpdateOperation?>> observe(String operation) =>
      _command('observe', {'operation': operation}, _operation);

  // Play requires a lease or an operation ID for every mutation.
  @override
  Future<PlatformResult<StoreUpdateOutcome>> start({
    required bool immediate,
  }) async => PlatformResult.withStatus(_legacyStatus);

  @override
  Future<PlatformResult<void>> complete() async =>
      PlatformResult.withStatus(_legacyStatus);

  PlatformStatus get _legacyStatus =>
      supported ? PlatformStatus.unavailable : PlatformStatus.unsupported;

  static StoreUpdateOperation? _operation(Map<Object?, Object?>? value) {
    if (value == null) return null;
    return StoreUpdateOperation(
      id: value['id'] as String,
      immediate: value['immediate'] as bool,
      versionCode: value['versionCode'] as int?,
      phase: StoreUpdatePhase.values.byName(value['phase'] as String),
      completionAttempt: value['completionAttempt'] as int? ?? 0,
      completionFailed: value['completionFailed'] as bool? ?? false,
    );
  }

  Future<PlatformResult<T>> _command<T>(
    String command,
    Map<String, Object?>? arguments,
    T Function(Map<Object?, Object?>?) decode,
  ) async {
    if (!supported) {
      return PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    try {
      final result = await _channel.invokeMapMethod<Object?, Object?>(
        command,
        arguments,
      );
      return PlatformResult.ok(decode(result));
    } on MissingPluginException {
      return PlatformResult.withStatus(PlatformStatus.unavailable);
    } on PlatformException catch (error) {
      return PlatformResult.withStatus(switch (error.code) {
        'unavailable' => PlatformStatus.unavailable,
        'timedOut' => PlatformStatus.timedOut,
        _ => PlatformStatus.failed,
      });
    } on TypeError {
      return PlatformResult.withStatus(PlatformStatus.failed);
    } on ArgumentError {
      return PlatformResult.withStatus(PlatformStatus.failed);
    }
  }
}

/// Native Google adapter with account and generation checks around awaits.
final class PlayGoogleAuth implements GoogleAuthPort {
  /// No singleton initialization takes place during construction.
  PlayGoogleAuth();
  @override
  final GoogleSignInPort native = PlayGoogleSignIn();
  google.GoogleSignInAccount? _account;
  int _revision = 0;
  Future<void>? _initialization;
  (String?, String?)? _clientIds;
  @override
  bool get supported => _store;
  @override
  Future<PlatformResult<void>> initialize({
    String? clientId,
    String? serverClientId,
  }) async {
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    final ids = (clientId, serverClientId);
    if (_clientIds != null && _clientIds != ids) {
      return const PlatformResult.withStatus(PlatformStatus.failed);
    }
    _clientIds = ids;
    return _result(() async {
      await (_initialization ??= google.GoogleSignIn.instance.initialize(
        clientId: clientId,
        serverClientId: serverClientId,
      ));
    });
  }

  @override
  Future<PlatformResult<GoogleIdentity>> authenticate() async {
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    if (_initialization == null) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    final revision = ++_revision;
    _account = null;
    final result = await _result(() async {
      await _initialization;
      final account = await google.GoogleSignIn.instance.authenticate();
      if (revision == _revision) _account = account;
      return GoogleIdentity(
        id: account.id,
        email: account.email,
        idToken: account.authentication.idToken,
      );
    });
    return revision == _revision
        ? result
        : const PlatformResult.withStatus(PlatformStatus.unavailable);
  }

  @override
  Future<PlatformResult<String>> accessToken({
    required String expectedAccountId,
    required List<String> scopes,
    required bool promptIfNecessary,
  }) async {
    final account = _account;
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    if (account == null || account.id != expectedAccountId) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    final revision = _revision;
    final result = await _result(() async {
      final client = account.authorizationClient;
      final authorization =
          await client.authorizationForScopes(scopes) ??
          (promptIfNecessary ? await client.authorizeScopes(scopes) : null);
      return authorization?.accessToken;
    });
    if (revision != _revision) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    if (result.value == null) {
      return PlatformResult.withStatus(
        result.status == PlatformStatus.ok
            ? PlatformStatus.unavailable
            : result.status,
      );
    }
    return PlatformResult.ok(result.value!);
  }

  @override
  Future<PlatformResult<GoogleIdentity?>> restore() async {
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    if (_initialization == null) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    final revision = ++_revision;
    _account = null;
    final result = await _result<GoogleIdentity?>(() async {
      await _initialization;
      final account = await google.GoogleSignIn.instance
          .attemptLightweightAuthentication();
      if (revision == _revision) _account = account;
      return account == null
          ? null
          : GoogleIdentity(
              id: account.id,
              email: account.email,
              idToken: account.authentication.idToken,
            );
    });
    return revision == _revision
        ? result
        : const PlatformResult.withStatus(PlatformStatus.unavailable);
  }

  @override
  Future<PlatformResult<void>> disconnect() async {
    _revision++;
    _account = null;
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unsupported);
    }
    return _result(google.GoogleSignIn.instance.disconnect);
  }
}

/// Existing Android Firebase Installation ID bridge, without a Firebase package.
final class PlayPush implements PushPort {
  /// Does not subscribe or touch native state until used.
  PlayPush();
  static const _methods = MethodChannel(
    'com.marko.unboundchat/hermes_fcm/methods',
  );
  static const _events = EventChannel(
    'com.marko.unboundchat/hermes_fcm/events',
  );
  @override
  bool get supported => _android;
  @override
  Future<PlatformResult<PushRegistration>> current() async {
    if (!supported) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    final result = await _result(
      () => _methods.invokeMethod<String>('currentInstallationId'),
    );
    return result.status == PlatformStatus.ok
        ? _registration(result.value)
        : PlatformResult.withStatus(result.status);
  }

  @override
  Stream<PlatformResult<PushRegistration>> get changes => !supported
      ? const Stream.empty()
      : _events
            .receiveBroadcastStream()
            .where(
              (event) =>
                  event is Map &&
                  (event['type'] == 'registered' ||
                      event['type'] == 'unregistered'),
            )
            .map((event) => _registration((event as Map)['installation_id']))
            .transform(
              StreamTransformer.fromHandlers(
                handleError: (error, stack, sink) => sink.add(
                  PlatformResult.withStatus(
                    error is TimeoutException
                        ? PlatformStatus.timedOut
                        : PlatformStatus.unavailable,
                  ),
                ),
              ),
            );
}

PlatformResult<PushRegistration> _registration(Object? id) =>
    id is String && RegExp(r'^[cdef][A-Za-z0-9_-]{21}$').hasMatch(id)
    ? PlatformResult.ok(
        PushRegistration(
          provider: PushProvider.firebaseInstallation,
          credential: id,
        ),
      )
    : const PlatformResult.withStatus(PlatformStatus.unavailable);
