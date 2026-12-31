// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'hermes_binding_migration_registry.dart';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/log_ref.dart';
import '../e2e/device_key_store.dart';
import '../storage/secure_storage_read_cache.dart';
import '../e2e/agent_profile.dart';
import '../e2e/add_code_diagnostics.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../e2e/protocol/protocol.dart';

/// A protected route refusal, distinguished from corrupt protected storage.
/// FormatException compatibility preserves existing fail-closed consumers.
final class HermesLegacyRouteBlocked extends FormatException
    with LoggableError {
  const HermesLegacyRouteBlocked() : super('downgrade_refused');

  @override
  String get errorCode => AppErrorCode.hermesLegacyRouteBlocked;
}

/// Pairing pins transport and mailbox routing per gateway. Absence means a
/// legacy gateway; unreadable protected state never means absence.
final class HermesE2eGatewayStore {
  HermesE2eGatewayStore({
    required LocalDataIdentity identity,
    required this.requireCurrent,
    this.onEnrolled,
    this.bindingMigrations,
    FlutterSecureStorage storage = DeviceKeyStore.platformStorage,
  }) : _storage = storage,
       _identity = identity,
       _identityKey = identity.namespace ?? 'guest',
       _generation = _generations[identity.namespace ?? 'guest'] ?? 0,
       _key = 'unboundchat.${identity.namespace ?? 'guest'}.e2e_gateways_v1';
  final HermesBindingMigrationRegistry? bindingMigrations;
  final FlutterSecureStorage _storage;
  SecureStorageReadCache get _cache =>
      SecureStorageReadCache.forStore(_storage);

  Future<String?> _readKey(String key) =>
      _cache.read(key, () => _storage.read(key: key));

  Future<void> _writeKey(String key, String value) =>
      _cache.mutate(key, () => _storage.write(key: key, value: value));
  final LocalDataIdentity _identity;
  final String _key;
  final String _identityKey;
  final int _generation;
  final void Function() requireCurrent;
  final void Function(String)? onEnrolled;
  static final _routeChanges = StreamController<String>.broadcast();

  /// Whether any route observer remains attached to the shared stream.
  @visibleForTesting
  static bool get hasRouteListeners => _routeChanges.hasListener;

  static final _profileChanges = StreamController<String>.broadcast();
  static final _queues = <String, Future<void>>{};
  static final _generations = <String, int>{};

  void _requireOwner() {
    requireCurrent();
    if (_generation != (_generations[_identityKey] ?? 0)) {
      protocolFail('recovery_blocked');
    }
  }

  /// Stops old registry writers before the partition's protocol keys are wiped.
  static Future<void> quiesceIdentity(LocalDataIdentity identity) async {
    final id = identity.namespace ?? 'guest';
    _generations[id] = (_generations[id] ?? 0) + 1;
    await _queues['unboundchat.$id.e2e_gateways_v1'];
  }

  Future<T> _serial<T>(Future<T> Function() action) async {
    final previous = _queues[_key];
    final done = Completer<void>();
    _queues[_key] = done.future;
    try {
      if (previous != null) {
        await previous;
      }
      _requireOwner();
      final result = await action();
      _requireOwner();
      return result;
    } on HermesRuntimeNotReadyException {
      rethrow;
    } on FormatException {
      rethrow;
    } on Object {
      throw StateError('E2E gateway state unavailable');
    } finally {
      done.complete();
      if (identical(_queues[_key], done.future)) {
        unawaited(_queues.remove(_key));
      }
    }
  }

  Future<Map<String, dynamic>> _read() async {
    final raw = await _readKey(_key);
    if (raw == null) {
      return {};
    }
    final map = protocolMap(jsonDecode(raw));
    if (map.length > 256) {
      protocolFail('limit_exceeded');
    }
    for (final entry in map.entries) {
      requireBinding(entry.key);
      final row = protocolMap(entry.value);
      if (row['removing'] == true) {
        exact(row, ['removing']);
        continue;
      }
      exact(row, [
        'mode',
        'url',
        'routing',
        if (row.containsKey('legacySource')) 'legacySource',
        if (row.containsKey('agentProfile')) 'agentProfile',
      ]);
      if (row.containsKey('agentProfile')) {
        AgentProfile.fromJson(protocolMap(row['agentProfile']));
      }
      if (row.containsKey('legacySource')) {
        requireBinding(row['legacySource']);
      }
      if (row['mode'] != 'e2e_v1') {
        protocolFail('downgrade_refused');
      }
      validateHermesMailboxUrl(row['url'] as String);
      if (!['embedded', 'hosted'].contains(row['routing'])) {
        protocolFail('invalid_shape');
      }
    }
    for (final binding in map.keys.toList()) {
      if (map[binding]['removing'] == true) {
        await _finishRemoval(map, binding);
      }
    }
    return map;
  }

  /// Route-only notifications never interrupt a runtime for profile updates.
  Stream<void> get routeChanges =>
      _routeChanges.stream.where((key) => key == _key).map((_) {});

  Future<void> _write(Map<String, dynamic> map) async {
    final encoded = jsonEncode(map);
    _requireOwner();
    await _writeKey(_key, encoded);
    if (await _readKey(_key) != encoded) {
      protocolFail('recovery_blocked');
    }
  }

  /// The intent is one verified protected commit. Once durable, every registry
  /// reader rolls forward before exposing routes. Secret-free retired records
  /// deliberately remain as fences: deleting them would let stale writers
  /// recreate keys or queued work after removal.
  Future<void> removeBinding(String binding) => _serial(() async {
    requireBinding(binding);
    final map = await _read();
    if (!map.containsKey(binding)) return;
    await _finishRemoval(map, binding);
  });

  Future<void> _finishRemoval(Map<String, dynamic> map, String binding) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalStarted,
      fields: {
        'binding': LogValue.ref(LogRef.gateway(binding)),
        'stage': LogValue.token('protected_commit'),
      },
    );
    var stage = 'protected_commit';
    try {
      final legacySource = map[binding]['legacySource'] as String?;
      if (legacySource != null) {
        stage = 'legacy_source_fence';
        final source = SecureProtocolStore(
          identity: _identity,
          binding: legacySource,
          storage: _storage,
          requireCurrent: _requireOwner,
        );
        if ((await source.readRecord()).state != ProtocolRecordState.retired) {
          await source.retire();
        }
        AppLogger.instance.event(
          LogEvents.apiE2eBindingRemovalOk,
          fields: {
            'binding': LogValue.ref(LogRef.gateway(binding)),
            'legacySource': LogValue.ref(LogRef.gateway(legacySource)),
            'stage': LogValue.token(stage),
            'reason': LogValue.token('migrated_source_retired'),
            'durationMs': LogValue.elapsed(watch.elapsed),
          },
        );
        stage = 'protected_commit';
      }
      // Commit the source fence before discarding migration provenance. A crash
      // leaves either that durable fence or the original route's downgrade pin.
      if (map[binding]['removing'] != true) {
        map[binding] = {'removing': true};
        await _write(map);
      }
      for (final record in ProtocolRecord.values) {
        final key = 'unboundchat.$_identityKey.e2e_v1.$binding.${record.name}';
        final raw = await _readKey(key);
        if (raw != null && protocolMap(jsonDecode(raw))['retired'] == true) {
          continue;
        }
        await SecureProtocolStore(
          identity: _identity,
          binding: binding,
          record: record,
          storage: _storage,
          requireCurrent: _requireOwner,
        ).retire();
      }
      map.remove(binding);
      await _write(map);
      _profileChanges.add(_key);
      _routeChanges.add(_key);
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalOk,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(binding)),
          'stage': LogValue.token('protected_commit'),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalFailed,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(binding)),
          'stage': LogValue.token(stage),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      rethrow;
    }
  }

  Future<Map<String, dynamic>> gateways() => _serial(() async {
    final map = await _read();
    for (final binding in map.keys.toList()) {
      final protocol = SecureProtocolStore(
        identity: _identity,
        binding: binding,
        storage: _storage,
        requireCurrent: requireCurrent,
      );
      late final ({ProtocolRecordState state, Map<String, dynamic>? snapshot})
      record;
      try {
        record = await protocol.readRecord();
      } on Object catch (error) {
        // A corrupt record remains in the raw registry so the existing startup
        // sweep reports a settled error and removal recovery can exclude it.
        // Neither owner admits an unreadable record to the runtime.
        AppLogger.instance.event(
          LogEvents.apiAgentRemovalFailed,
          fields: {
            'binding': LogValue.ref(LogRef.gateway(binding)),
            'stage': LogValue.token('resume'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.agentRemovalFailed),
          },
        );
        continue;
      }
      if (record.snapshot?['addCode'] == null) continue;
      try {
        await protocol.requireAddCodeAdmission(record.snapshot!);
        // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
      } on Object catch (error) {
        addCodeEvent(AddCodeOperation.reconcile, 'route_blocked', error: error);
        map.remove(binding);
      }
    }
    return map;
  });

  /// Only provenance already validated in protected storage is seed authority.
  Future<Map<String, String>> protectedMigrationSources({
    required String ownerId,
  }) => _serial(() async {
    if (_identity.userId != ownerId) protocolFail('forbidden');
    final rows = await _read();
    return {
      for (final row in rows.entries)
        if (row.value['legacySource'] case final String source) source: row.key,
    };
  });

  /// Updates arrive only after connector signature and EXACT payload admission.
  Future<void> saveAgentProfile(String binding, AgentProfile profile) =>
      _serial(() async {
        final verified = AgentProfile.fromJson(profile.toJson());
        final map = await _read();
        final row = map[binding];
        if (row == null) protocolFail('forbidden');
        row['agentProfile'] = verified.toJson();
        final encoded = jsonEncode(map);
        _requireOwner();
        await _writeKey(_key, encoded);
        if (await _readKey(_key) != encoded) {
          protocolFail('recovery_blocked');
        }
        _profileChanges.add(_key);
      });

  /// Profile updates do not rebuild routes or interrupt an active E2E session.
  Stream<Map<String, AgentProfile>> watchAgentProfiles() =>
      Stream.multi((sink) {
        Future<void> read() async {
          try {
            final rows = await gateways();
            sink.add({
              for (final entry in rows.entries)
                if (entry.value['agentProfile'] != null)
                  entry.key: AgentProfile.fromJson(
                    protocolMap(entry.value['agentProfile']),
                  ),
            });
          } on Object catch (error, stack) {
            AppLogger.instance.event(
              LogEvents.apiAgentProfileFailed,
              fields: {
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.agentProfileReadFailed,
                ),
              },
            );
            sink.addError(error, stack);
          }
        }

        final subscription = _profileChanges.stream.listen((key) {
          if (key == _key) unawaited(read());
        });
        sink.onCancel = subscription.cancel;
        unawaited(read());
      });

  /// Only a verified pairing/list commit can install a gateway. This method
  /// never accepts an advertised plaintext mode or an unsigned device list.
  Future<void> paired(
    SecureProtocolStore protocol, {
    required String url,
    required String routing,
    String? legacySource,
  }) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiHermesPairingStarted,
      fields: {
        'stage': LogValue.token('gateway_pin'),
        'binding': LogValue.ref(LogRef.gateway(protocol.binding)),
        'legacySource': LogValue.ref(LogRef.gateway(legacySource)),
        'migration': LogValue.flag(legacySource != null),
      },
    );
    // Pairing controllers own terminal failure reporting and retry feedback.
    validateHermesMailboxUrl(url);
    if (legacySource != null) {
      requireBinding(legacySource);
      if (legacySource == protocol.binding) {
        protocolFail('revision_conflict');
      }
    }
    if (!['embedded', 'hosted'].contains(routing)) {
      protocolFail('invalid_shape');
    }
    await protocol.transaction((s) async {
      await protocol.requireAddCodeAdmission(s);
      if (s['mode'] != 'e2e_v1' ||
          s['list']?['body']['binding'] != protocol.binding) {
        protocolFail('downgrade_refused');
      }
      s['mailbox'] = {'url': url, 'routing': routing};
    });
    String? pinnedLegacySource;
    var routeChanged = false;
    var newlyEnrolled = false;
    await _serial(() async {
      final map = await _read();
      // Pairing can queue behind removal after its first protocol commit.
      // Recheck the retired fence inside the registry's serial boundary.
      await protocol.requireAddCodeAdmission(await protocol.readSnapshot());
      final previous = map[protocol.binding];
      newlyEnrolled = previous == null;
      routeChanged =
          previous == null ||
          previous['mode'] != 'e2e_v1' ||
          previous['url'] != url ||
          previous['routing'] != routing;
      final profile = map[protocol.binding]?['agentProfile'];
      // A later pairing/list commit cannot turn a migrated source back into
      // an eligible plaintext route by omitting its migration provenance.
      // A screen's source ID is navigation context, not evidence that the
      // authenticated connector is the same agent. Preserve historical pins,
      // but do not mint new migration authority without an identity proof.
      pinnedLegacySource = map[protocol.binding]?['legacySource'] as String?;
      map[protocol.binding] = {
        'mode': 'e2e_v1',
        'url': url,
        'routing': routing,
        'legacySource': ?pinnedLegacySource,
        'agentProfile': ?profile,
      };
      if (map.length > 256) {
        protocolFail('limit_exceeded');
      }
      final encoded = jsonEncode(map);
      _requireOwner();
      await _writeKey(_key, encoded);
      if (await _readKey(_key) != encoded) {
        protocolFail('recovery_blocked');
      }
    });
    // List refreshes and restored routes cannot renew enrollment recovery.
    if (newlyEnrolled) onEnrolled?.call(protocol.binding);
    // SQL rows may stay identical when a protected route becomes eligible.
    // Notify only real route changes; profile/list refreshes keep their owner.
    if (routeChanged) _routeChanges.add(_key);
    if (legacySource != null && legacySource != pinnedLegacySource) {
      const error = FormatException('migration_identity_unverified');
      AppLogger.instance.event(
        LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('gateway_pin'),
          'reason': LogValue.token('migration_identity_unverified'),
          'gateway': LogValue.ref(LogRef.gateway(protocol.binding)),
          'legacySource': LogValue.ref(LogRef.gateway(legacySource)),
          'errorCode': LogValue.errorCode(
            AppErrorCode.hermesMigrationIdentityUnverified,
          ),
          'errorRuntimeType': LogValue.errorType(error),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    }
    AppLogger.instance.event(
      LogEvents.apiHermesPairingOk,
      fields: {
        'stage': LogValue.token('gateway_pin'),
        'binding': LogValue.ref(LogRef.gateway(protocol.binding)),
        'legacySource': LogValue.ref(LogRef.gateway(pinnedLegacySource)),
        'migration': LogValue.flag(pinnedLegacySource != null),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
  }

  /// Enforced before HTTP, live socket, media, push and preview credentials.
  Future<void> requireLegacy(String gatewayId) => _serial(() async {
    final map = await _read();
    if (map.containsKey(gatewayId) ||
        map.values.any((r) => r['legacySource'] == gatewayId)) {
      throw const HermesLegacyRouteBlocked();
    }
    // Saved chats outlive removal. Their old encrypted identity must never
    // become eligible for a plaintext legacy transport after the route is gone.
    final retired = await _readKey(
      'unboundchat.$_identityKey.e2e_v1.$gatewayId.state',
    );
    if (retired != null &&
        protocolMap(jsonDecode(retired))['retired'] == true) {
      throw const HermesLegacyRouteBlocked();
    }
  });
}

/// The QR pins the TLS URL. No redirects, insecure URL or secret query exists.
Uri validateHermesMailboxUrl(String value) {
  final u = Uri.tryParse(value);
  if (u == null ||
      !['wss', 'https'].contains(u.scheme) ||
      !u.hasAuthority ||
      u.host.isEmpty ||
      (u.hasPort && (u.port < 1 || u.port > 65535)) ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      u.path != '/e2e/v1' ||
      u.toString() != value) {
    protocolFail('invalid_mailbox_url');
  }
  return u.replace(scheme: 'wss');
}
