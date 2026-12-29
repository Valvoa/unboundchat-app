// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/utils/log_ref.dart';

import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../services/api/provider_api_key.dart';
import '../../../../services/api/self_hosted_service.dart';
import '../../domain/models/self_hosted_api_key_edit.dart';
import '../../domain/models/self_hosted_endpoint.dart';

/// Repository for managing self-hosted LLM endpoint configurations.
///
/// Stores endpoint metadata in SharedPreferences and API keys
/// in immutable SecureStorage records referenced by metadata. Legacy keys are
/// migrated before editing; a cleanup journal retains uncertain-write records.
class SelfHostedEndpointRepository {
  static const _endpointsKey = 'self_hosted_endpoints';
  static const _apiKeyPrefix = 'self_hosted_key_';
  static const _credentialPrefix = 'self_hosted_credential_';
  static const _cleanupKey = 'self_hosted_credential_cleanup';
  static final _tails = <String, Future<void>>{};

  Future<T> _serialize<T>(Future<T> Function() action) {
    final key = _scopedEndpointsKey;
    final result = (_tails[key] ?? Future<void>.value()).then((_) => action());
    // log-hygiene: ignore The returned original future reports the failure to
    // the repository caller; this continuation only keeps the queue usable.
    _tails[key] = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('self_hosted_endpoint_repository'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
      },
    );
    return result;
  }

  final SecureStorageService _secureStorage;
  final LocalDataIdentity _identity;
  final Future<SharedPreferences> Function() _preferences;

  SelfHostedEndpointRepository({
    required SecureStorageService secureStorage,
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    Future<SharedPreferences> Function()? preferences,
  }) : _secureStorage = secureStorage,
       _identity = identity,
       _preferences = preferences ?? SharedPreferences.getInstance;

  String get _scopedEndpointsKey =>
      localDataPreferenceKey(_identity, _endpointsKey);

  /// Load all configured endpoints.
  Future<List<SelfHostedEndpoint>> getEndpoints() => _serialize(_getEndpoints);

  Future<List<SelfHostedEndpoint>> _getEndpoints() async {
    final prefs = await _preferences();
    await prefs.reload();
    final jsonStr = prefs.getString(_scopedEndpointsKey);
    if (jsonStr == null) {
      await _reconcileCredentials([]);
      return [];
    }

    final List<SelfHostedEndpoint> endpoints;
    try {
      final list = jsonDecode(jsonStr) as List;
      endpoints = list
          .map((e) => SelfHostedEndpoint.fromJson(e as Map<String, dynamic>))
          .toList();
      AppLogger.instance.event(
        LogEvents.modelSelfHostedEndpointLoadTrace,
        fields: {'endpointCount': LogValue.count(endpoints.length)},
      );
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.modelSelfHostedEndpointLoadFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidFormat),
        },
        error: e,
        stackTrace: st,
        localErrorDetail: false,
      );
      // An unreadable snapshot is not an empty store: edits and credential
      // reconciliation must stop until the original metadata can be read.
      rethrow;
    }
    var migrated = false;
    for (var i = 0; i < endpoints.length; i++) {
      final endpoint = endpoints[i];
      if (endpoint.credentialId != null) continue;
      final legacyKey = '$_apiKeyPrefix${endpoint.id}';
      final secret = await _secureStorage.read(legacyKey);
      final credentialId = await _stageCredential(secret);
      await _journalCleanup(legacyKey);
      endpoints[i] = endpoint.copyWith(credentialId: credentialId);
      migrated = true;
    }
    if (migrated) await _saveEndpoints(endpoints);
    await _reconcileCredentials(endpoints);
    return endpoints;
  }

  String get _scopedCleanupKey =>
      localDataPreferenceKey(_identity, _cleanupKey);

  Future<void> _journalCleanup(String key) async {
    final prefs = await _preferences();
    final pending =
        (jsonDecode(prefs.getString(_scopedCleanupKey) ?? '[]') as List)
            .cast<String>()
            .toSet()
          ..add(key);
    await _saveCleanup(pending.toList());
  }

  // Migration preserves old credentials so invalid stored keys remain a
  // recoverable authentication state. Only new writes enforce admission.
  String? _normalizeNewCredential(String? secret) =>
      secret == null || secret.isEmpty
      ? null
      : normalizeProviderApiKey(
          secret,
          provider: 'self_hosted',
          invalidKey: () => SelfHostedException(
            'Authentication failed. Check your API key.',
            code: 'auth_error',
          ),
        );

  Future<String> _stageCredential(String? secret) async {
    if (secret == null || secret.isEmpty) return '';
    final id = const Uuid().v4();
    final key = '$_credentialPrefix$id';
    // Record ownership before the native write, whose result may be uncertain.
    await _journalCleanup(key);
    await _secureStorage.write(key, secret);
    return id;
  }

  Future<void> _reconcileCredentials(List<SelfHostedEndpoint> endpoints) async {
    final prefs = await _preferences();
    final pending =
        (jsonDecode(prefs.getString(_scopedCleanupKey) ?? '[]') as List)
            .cast<String>();
    if (pending.isEmpty) return;
    final referenced = {
      for (final endpoint in endpoints)
        if (endpoint.credentialId == null)
          '$_apiKeyPrefix${endpoint.id}'
        else if (endpoint.credentialId!.isNotEmpty)
          '$_credentialPrefix${endpoint.credentialId}',
    };
    final retained = <String>[];
    for (final key in pending) {
      if (!key.startsWith(_apiKeyPrefix) &&
          !key.startsWith(_credentialPrefix)) {
        continue;
      }
      if (referenced.contains(key)) {
        retained.add(key);
        continue;
      }
      try {
        await _secureStorage.delete(key);
      } catch (error, stackTrace) {
        retained.add(key);
        AppLogger.instance.event(
          LogEvents.modelSelfHostedEndpointCredentialDeleteDegraded,
          fields: {
            'phase': LogValue.token('credential_reconciliation'),
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.asyncReadFailed,
            ),
          },
          error: error,
          stackTrace: stackTrace,
          localErrorDetail: false,
        );
      }
    }
    if (retained.length != pending.length) {
      await _saveCleanup(retained);
    }
  }

  Future<void> _saveCleanup(List<String> keys) async {
    final prefs = await _preferences();
    final jsonStr = jsonEncode(keys);
    if (!await prefs.setString(_scopedCleanupKey, jsonStr)) {
      throw StateError('Endpoint credential journal was not persisted');
    }
    await prefs.reload();
    if (prefs.getString(_scopedCleanupKey) != jsonStr) {
      throw StateError('Endpoint credential journal verification failed');
    }
  }

  /// Save all endpoints.
  Future<void> _saveEndpoints(List<SelfHostedEndpoint> endpoints) async {
    final prefs = await _preferences();
    final jsonStr = jsonEncode(endpoints.map((e) => e.toJson()).toList());
    if (!await prefs.setString(_scopedEndpointsKey, jsonStr)) {
      throw StateError('Endpoint metadata was not persisted');
    }
    await prefs.reload();
    if (prefs.getString(_scopedEndpointsKey) != jsonStr) {
      throw StateError('Endpoint metadata verification failed');
    }
  }

  /// Add a new endpoint.
  Future<SelfHostedEndpoint> addEndpoint({
    required String name,
    required String baseUrl,
    String? apiKey,
  }) => _serialize(() async {
    final endpoints = await _getEndpoints();
    final credentialId = await _stageCredential(
      _normalizeNewCredential(apiKey),
    );
    final endpoint = SelfHostedEndpoint.create(
      name: name,
      baseUrl: baseUrl,
    ).copyWith(credentialId: credentialId);
    endpoints.add(endpoint);
    await _saveEndpoints(endpoints);

    AppLogger.instance.event(
      LogEvents.modelSelfHostedEndpointAddOk,
      fields: {
        'endpointId': LogValue.ref(LogRef.uuid(endpoint.id)),
        'hasApiKey': LogValue.flag(apiKey != null && apiKey.isNotEmpty),
      },
    );
    return endpoint;
  });

  /// Update an existing endpoint.
  Future<void> updateEndpoint(
    SelfHostedEndpoint updated, {
    required SelfHostedApiKeyEdit apiKeyEdit,
  }) => _serialize(() async {
    final endpoints = await _getEndpoints();
    final index = endpoints.indexWhere((e) => e.id == updated.id);
    if (index == -1) return;

    final previous = endpoints[index];
    var credentialId = previous.credentialId!;
    switch (apiKeyEdit.mode) {
      case SelfHostedApiKeyEditMode.keep:
        if (credentialId.isNotEmpty &&
            !SelfHostedEndpoint.hasSameOrigin(
              previous.baseUrl,
              updated.baseUrl,
            ) &&
            !apiKeyEdit.confirmReuseAcrossOrigins) {
          throw StateError(
            'Credential reuse across endpoint origins was not confirmed',
          );
        }
        break;
      case SelfHostedApiKeyEditMode.replace:
        credentialId = await _stageCredential(
          _normalizeNewCredential(apiKeyEdit.replacement),
        );
        break;
      case SelfHostedApiKeyEditMode.remove:
        credentialId = '';
        break;
    }

    endpoints[index] = updated.copyWith(
      credentialId: credentialId,
      routingRevision:
          SelfHostedEndpoint.normalizeBaseUrl(previous.baseUrl) ==
              SelfHostedEndpoint.normalizeBaseUrl(updated.baseUrl)
          ? previous.routingRevision ?? const Uuid().v4()
          : const Uuid().v4(),
    );
    // Never roll back a credential: verification failure may follow a durable
    // metadata commit. The next read reloads metadata and reconciles the journal.
    await _saveEndpoints(endpoints);
    await _reconcileCredentials(endpoints);

    AppLogger.instance.event(
      LogEvents.modelSelfHostedEndpointUpdateOk,
      fields: {'endpointId': LogValue.ref(LogRef.uuid(updated.id))},
    );
  });

  /// Delete an endpoint and its API key.
  Future<void> deleteEndpoint(String endpointId) => _serialize(() async {
    final endpoints = await _getEndpoints();
    for (final endpoint in endpoints.where((e) => e.id == endpointId)) {
      if (endpoint.credentialId != null && endpoint.credentialId!.isNotEmpty) {
        await _journalCleanup('$_credentialPrefix${endpoint.credentialId}');
      }
    }
    await _journalCleanup('$_apiKeyPrefix$endpointId');
    endpoints.removeWhere((e) => e.id == endpointId);
    await _saveEndpoints(endpoints);

    await _reconcileCredentials(endpoints);

    AppLogger.instance.event(
      LogEvents.modelSelfHostedEndpointDeleteOk,
      fields: {'endpointId': LogValue.ref(LogRef.uuid(endpointId))},
    );
  });

  /// Toggle an endpoint's enabled state.
  Future<void> toggleEndpoint(String endpointId, bool isEnabled) =>
      _serialize(() async {
        final endpoints = await _getEndpoints();
        final index = endpoints.indexWhere((e) => e.id == endpointId);
        if (index == -1) return;

        endpoints[index] = endpoints[index].copyWith(isEnabled: isEnabled);
        await _saveEndpoints(endpoints);

        AppLogger.instance.event(
          LogEvents.modelSelfHostedEndpointToggleTrace,
          fields: {
            'endpointId': LogValue.ref(LogRef.uuid(endpointId)),
            'isEnabled': LogValue.flag(isEnabled),
          },
        );
      });

  /// Migrates a legacy endpoint before device-local consent may be granted.
  /// The verified write is serialized with all endpoint edits; no saved grant
  /// or private URL is added to endpoint metadata.
  Future<SelfHostedEndpoint?> ensureConsentRoutingRevision(
    String endpointId,
  ) => _serialize(() async {
    final endpoints = await _getEndpoints();
    final index = endpoints.indexWhere((endpoint) => endpoint.id == endpointId);
    if (index < 0) return null;
    final endpoint = endpoints[index];
    final revision = endpoint.routingRevision;
    if (revision != null && RegExp(r'^[a-fA-F0-9-]{36}$').hasMatch(revision)) {
      return endpoint;
    }
    final migrated = endpoint.copyWith(routingRevision: const Uuid().v4());
    endpoints[index] = migrated;
    await _saveEndpoints(endpoints);
    return migrated;
  });

  /// Get the API key for an endpoint (if any).
  Future<String?> getApiKey(String endpointId) => _serialize(() async {
    final endpoints = await _getEndpoints();
    final matches = endpoints.where((endpoint) => endpoint.id == endpointId);
    if (matches.length != 1) return null;
    final id = matches.single.credentialId;
    if (id == null) return _secureStorage.read('$_apiKeyPrefix$endpointId');
    if (id.isEmpty) return null;
    return _secureStorage.read('$_credentialPrefix$id');
  });

  /// Read route metadata and its credential in one serialized admission check.
  /// Mutations cannot interleave an enabled snapshot with a different key read.
  Future<bool> isEndpointCurrent(SelfHostedEndpoint expected, String? apiKey) =>
      _serialize(() async {
        final endpoints = await _getEndpoints();
        final matches = endpoints.where(
          (endpoint) => endpoint.id == expected.id,
        );
        if (matches.length != 1) return false;
        final endpoint = matches.single;
        if (!endpoint.isEnabled ||
            endpoint.baseUrl != expected.baseUrl ||
            endpoint.routingRevision != expected.routingRevision ||
            endpoint.credentialId != expected.credentialId) {
          return false;
        }
        final id = endpoint.credentialId;
        final currentKey = id == null
            ? await _secureStorage.read('$_apiKeyPrefix${endpoint.id}')
            : id.isEmpty
            ? null
            : await _secureStorage.read('$_credentialPrefix$id');
        return currentKey == apiKey;
      });

  /// Check if any enabled endpoints exist.
  Future<bool> hasEnabledEndpoints() async {
    final endpoints = await getEndpoints();
    return endpoints.any((e) => e.isEnabled);
  }
}
