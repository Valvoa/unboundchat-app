// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';

class _Settings extends Mock implements SettingsSyncService {}

class Device {
  Map<String, String> keys = {};
  final secure = <String, String>{};
  Map<String, Object> preferences = {};
  late ApiKeySyncService service;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSecureStorageService storage;
  late SyncEncryptionService encryption;
  bool canWrite = true;
  bool failImport = false;
  bool failAgreement = false;
  int imports = 0;
  ApiKeySyncConflict? signal;
  void Function(ApiKeySyncConflict?)? publish;
  void Function()? beforeCompare;
  Completer<void>? keyLock;

  ApiKeySyncService restart() => ApiKeySyncService(
    encryption: encryption,
    auth: auth,
    storage: storage,
    supabase: adapter,
    ownershipGuard: SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('rotation-account'),
      currentSupabaseUserId: () => 'rotation-account',
    ),
  );

  Future<T> run<T>(Future<T> Function() action) async {
    SharedPreferences.setMockInitialValues(preferences);
    final result = await action();
    final prefs = await SharedPreferences.getInstance();
    preferences = {for (final key in prefs.getKeys()) key: prefs.get(key)!};
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Device a;
  late Device b;
  setUp(() async {
    final server = FakeSyncServer.entitled();
    const user = 'rotation-account';
    final client = server.newClient(userId: user);
    await client.writeProfile({'id': user, 'reset_generation': 0});
    final encryption = await initTestEncryption();
    Future<Device> device() async {
      final d = Device();
      final auth = d.auth = MockSyncAuthService();
      when(() => auth.userId).thenReturn(user);
      when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      final storage = d.storage = MockSecureStorageService();
      when(
        () => storage.read(any()),
      ).thenAnswer((call) async => d.secure[call.positionalArguments.first]);
      when(() => storage.write(any(), any())).thenAnswer((call) async {
        d.secure[call.positionalArguments.first as String] =
            call.positionalArguments.last as String;
      });
      when(() => storage.exportAllApiKeys()).thenAnswer((_) async {
        return Map.of(d.keys);
      });
      when(
        () => storage.importAllApiKeys(
          any(),
          clearExisting: any(named: 'clearExisting'),
        ),
      ).thenAnswer((call) async {
        final incoming = call.positionalArguments.first as Map<String, String>;
        d.keys = call.namedArguments[#clearExisting] == true
            ? Map.of(incoming)
            : {...d.keys, ...incoming};
      });
      when(
        () => storage.compareAndReplaceApiKeys(
          any(),
          any(),
          onAgreed: any(named: 'onAgreed'),
        ),
      ).thenAnswer((call) async {
        d.beforeCompare?.call();
        final expected = call.positionalArguments[0] as Map<String, String>;
        if (expected.length != d.keys.length ||
            expected.entries.any((e) => d.keys[e.key] != e.value)) {
          return false;
        }
        if (d.failImport) throw StateError('test storage failure');
        d.keys = Map.of(call.positionalArguments[1] as Map<String, String>);
        if (d.failAgreement) throw StateError('test interrupted agreement');
        d.keyLock = Completer<void>();
        try {
          await (call.namedArguments[#onAgreed] as Future<void> Function()?)
              ?.call();
        } finally {
          d.keyLock!.complete();
          d.keyLock = null;
        }
        return true;
      });
      d.adapter = FakeSupabaseAdapter(client);
      d.encryption = encryption;
      d.service = ApiKeySyncService(
        canWrite: () => d.canWrite,
        onConflict: (value) {
          d.signal = value;
          d.publish?.call(value);
        },
        onImported: () => d.imports++,
        encryption: encryption,
        auth: auth,
        storage: storage,
        supabase: d.adapter,
        ownershipGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated(user),
          currentSupabaseUserId: () => auth.userId,
        ),
      );
      return d;
    }

    a = await device();
    b = await device();
    a.keys = {'api_key_openrouter': 'original', 'api_key_openai': 'second'};
    expect(await a.run(() => a.service.pushApiKeys()), isTrue);
    expect(await b.run(() => b.service.pullApiKeys()), isTrue);
  });

  test(
    'lost secure storage restores keys and leaves the other device intact',
    () async {
      final before = await b.adapter.client.readProfile();
      final original = Map.of(a.keys);
      b.keys.clear();
      b.secure.clear();
      final result = await b.run(() => b.service.reconcile());
      await a.run(() => a.service.reconcile());
      expect(result, ApiKeyPushResult.pulled);
      expect(await b.adapter.client.readProfile(), before);
      expect(a.keys, original);
      expect(b.keys, original);
    },
  );

  test('an offline last deletion reaches both devices after restart', () async {
    b.keys.remove('api_key_openai');
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pushed);
    expect(await a.run(() => a.service.reconcile()), ApiKeyPushResult.pulled);
    b.keys.remove('api_key_openrouter');
    final restarted = b.restart();
    expect(await b.run(() => restarted.reconcile()), ApiKeyPushResult.pushed);
    final profile = (await b.adapter.client.readProfile())!;
    expect(profile['api_keys_revision'], 3);
    expect(profile['encrypted_api_keys'], isNull);
    expect(profile['api_keys_nonce'], isNull);
    expect(await a.run(() => a.service.reconcile()), ApiKeyPushResult.pulled);
    expect(a.keys, isEmpty);
  });

  test('upgrade enrolls identical keys before a later deletion', () async {
    b.secure.clear();
    final before = await b.adapter.client.readProfile();
    expect(
      await b.run(() => b.service.reconcile()),
      ApiKeyPushResult.unchanged,
    );
    expect(await b.adapter.client.readProfile(), before);
    expect(b.secure.values.single, matches(RegExp(r'^[0-9a-f]{64}$')));
    b.keys.clear();
    expect(await b.run(() => b.restart().reconcile()), ApiKeyPushResult.pushed);
  });

  test('upgrade uploads an addition preserving all cloud values', () async {
    b.secure.clear();
    b.keys['api_key_google'] = 'added';
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pushed);
    expect(await a.run(() => a.service.reconcile()), ApiKeyPushResult.pulled);
    expect(a.keys, b.keys);
  });

  for (final change in ['rotation', 'partial deletion', 'last deletion']) {
    test('unwitnessed intact device pulls a remote $change', () async {
      b.secure.clear();
      switch (change) {
        case 'rotation':
          a.keys['api_key_openai'] = 'rotated';
        case 'partial deletion':
          a.keys.remove('api_key_openai');
        case 'last deletion':
          a.keys.clear();
      }
      expect(await a.run(() => a.service.reconcile()), ApiKeyPushResult.pushed);
      final before = await b.adapter.client.readProfile();
      expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pulled);
      expect(b.keys, a.keys);
      expect(b.signal, isNull);
      expect(b.secure, a.secure);
      expect(await b.adapter.client.readProfile(), before);
      expect(
        await b.run(() => b.restart().reconcile()),
        ApiKeyPushResult.unchanged,
      );
    });
  }

  for (final change in [
    'reentered',
    'new provider',
    'rotation',
    'partial deletion',
  ]) {
    test('unwitnessed $change converges without dropping providers', () async {
      b.secure.clear();
      switch (change) {
        case 'reentered':
          b.keys = {'api_key_openai': 'rotated'};
        case 'new provider':
          b.keys = {'api_key_google': 'added'};
        case 'rotation':
          b.keys['api_key_openai'] = 'rotated';
        case 'partial deletion':
          b.keys.remove('api_key_openai');
      }
      final expected = {...a.keys, ...b.keys};
      final importing = change == 'partial deletion';
      final before = await b.adapter.client.readProfile();
      expect(
        await b.run(() => b.service.reconcile()),
        importing ? ApiKeyPushResult.pulled : ApiKeyPushResult.pushed,
      );
      expect(b.keys, expected);
      expect(b.imports, change == 'rotation' ? 1 : 2);
      expect(b.signal, isNull);
      expect(b.secure, a.secure);
      final after = await b.adapter.client.readProfile();
      if (importing) {
        expect(after, before);
      } else {
        expect(after!['api_keys_revision'], 2);
        expect(
          await a.run(() => a.service.reconcile()),
          ApiKeyPushResult.pulled,
        );
      }
      expect(a.keys, expected);
      expect(
        await b.run(() => b.restart().reconcile()),
        ApiKeyPushResult.unchanged,
      );
      expect(await b.adapter.client.readProfile(), after);
      if (importing) {
        b.keys.remove('api_key_openai');
        expect(
          await b.run(() => b.service.reconcile()),
          ApiKeyPushResult.pushed,
        );
        expect(
          await a.run(() => a.service.reconcile()),
          ApiKeyPushResult.pulled,
        );
        expect(a.keys, b.keys);
      }
    });
  }

  for (final pullOnly in [true, false]) {
    test(
      'unwitnessed union respects write denial (pullOnly=$pullOnly)',
      () async {
        b.secure.clear();
        b.keys = {'api_key_openai': 'rotated'};
        b.canWrite = pullOnly;
        final before = await b.adapter.client.readProfile();
        final preferences = Map.of(b.preferences);
        final outcome = await b.run(
          () => captureApiKeySyncOutcome(
            () => b.service.reconcile(pullOnly: pullOnly),
          ),
        );
        expect(outcome.outcome, ApiKeyPushResult.blocked);
        expect(outcome.blockedReason, pullOnly ? 'pull_only' : 'write_denied');
        expect(b.keys, {'api_key_openai': 'rotated'});
        expect(b.preferences, preferences);
        expect(b.secure, isEmpty);
        expect(await b.adapter.client.readProfile(), before);
      },
    );
  }

  test(
    'unwitnessed union interrupted between cloud and local stays pending',
    () async {
      b.secure.clear();
      b.keys = {'api_key_openai': 'rotated'};
      final expected = {...a.keys, ...b.keys};
      b.failImport = true;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
      expect(lines.any((l) => l.contains('event=sync.push.failed')), isTrue);
      expect(
        jsonDecode(b.preferences.values.single as String)['pending'],
        isTrue,
      );
      expect(b.secure, isEmpty);
      expect(b.keys, {'api_key_openai': 'rotated'});
      final after = await b.adapter.client.readProfile();
      expect(after!['api_keys_revision'], 2);
      b.failImport = false;
      expect(
        await b.run(() => b.restart().reconcile()),
        ApiKeyPushResult.conflict,
      );
      expect(await a.run(() => a.service.reconcile()), ApiKeyPushResult.pulled);
      expect(a.keys, expected);
      expect(await b.adapter.client.readProfile(), after);
    },
  );

  test('unwitnessed changes on both sides still conflict', () async {
    b.secure.clear();
    b.keys = {'api_key_google': 'added'};
    a.keys['api_key_openai'] = 'rotated';
    expect(await a.run(() => a.service.reconcile()), ApiKeyPushResult.pushed);
    final before = await b.adapter.client.readProfile();
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.conflict);
    expect(b.keys, {'api_key_google': 'added'});
    expect(b.secure, isEmpty);
    expect(await b.adapter.client.readProfile(), before);
  });

  test(
    'another scope cannot witness deletion, even with a legacy hash',
    () async {
      b.secure.updateAll((_, _) => 'other-scope');
      b.preferences[localDataPreferenceKey(
            LocalDataIdentity.authenticated('rotation-account'),
            'api_key_sync_last_pushed_hash',
          )] =
          'legacy';
      b.keys.clear();
      b.canWrite = false;
      expect(
        await b.run(() => b.service.reconcile(pullOnly: true)),
        ApiKeyPushResult.pulled,
      );
      expect(b.keys, a.keys);
      expect(b.secure, a.secure);
    },
  );

  for (final point in ['before write', 'after write', 'missing readback']) {
    for (final deleted in [false, true]) {
      test(
        'degraded enrollment at $point retries silently (deleted=$deleted)',
        () async {
          final before = await b.adapter.client.readProfile();
          final preferences = Map.of(b.preferences);
          b.secure.clear();
          var interrupted = true;
          when(() => b.storage.write(any(), any())).thenAnswer((call) async {
            if (interrupted && point == 'missing readback') return;
            if (!interrupted || point == 'after write') {
              b.secure[call.positionalArguments.first as String] =
                  call.positionalArguments.last as String;
            }
            if (interrupted) throw StateError('interrupted witness');
          });
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          expect(
            await b.run(() => b.service.reconcile()),
            ApiKeyPushResult.unchanged,
          );
          expect(
            lines,
            contains(contains('event=sync.metadata_reconcile.degraded')),
          );
          expect(b.preferences, preferences);
          expect(b.secure.isNotEmpty, point == 'after write');
          expect(b.signal, isNull);
          interrupted = false;
          if (deleted) b.keys.clear();
          final restarted = b.restart();
          final result = await b.run(() => restarted.reconcile());
          expect(restarted.conflict, isNull);
          expect(b.secure, a.secure);
          if (deleted && point == 'after write') {
            expect(result, ApiKeyPushResult.pushed);
            expect(
              await a.run(() => a.service.reconcile()),
              ApiKeyPushResult.pulled,
            );
            expect(a.keys, isEmpty);
          } else {
            expect(
              result,
              deleted ? ApiKeyPushResult.pulled : ApiKeyPushResult.unchanged,
            );
            expect(b.keys, a.keys);
            expect(await b.adapter.client.readProfile(), before);
          }
        },
      );
    }
  }

  for (final transfer in ['pull', 'push', 'union']) {
    for (final fault in [
      'write refused',
      'readback refused',
      'missing readback',
    ]) {
      test('degraded enrollment after $transfer with $fault retries', () async {
        b.secure.clear();
        if (transfer == 'pull') {
          a.keys['api_key_openai'] = 'rotated';
          expect(
            await a.run(() => a.service.reconcile()),
            ApiKeyPushResult.pushed,
          );
        } else {
          if (transfer == 'union') b.keys.clear();
          b.keys['api_key_google'] = 'added';
        }
        final expected = transfer == 'pull'
            ? Map.of(a.keys)
            : {...a.keys, ...b.keys};
        var failing = true;
        var attempted = false;
        var locked = false;
        when(() => b.storage.write(any(), any())).thenAnswer((call) async {
          attempted = true;
          locked = b.keyLock != null;
          if (failing && fault == 'write refused') {
            throw StateError('PRIVATE_write');
          }
          if (failing && fault == 'missing readback') return;
          b.secure[call.positionalArguments.first as String] =
              call.positionalArguments.last as String;
        });
        when(() => b.storage.read(any())).thenAnswer((call) async {
          if (failing && attempted && fault == 'readback refused') {
            throw StateError('PRIVATE_read');
          }
          return b.secure[call.positionalArguments.first];
        });
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        expect(
          await b.run(() => b.service.reconcile()),
          transfer == 'pull'
              ? ApiKeyPushResult.pulled
              : ApiKeyPushResult.pushed,
        );
        expect(
          lines,
          contains(contains('event=sync.metadata_reconcile.degraded')),
        );
        expect(lines.join(), isNot(contains('PRIVATE_')));
        expect(locked, isTrue);
        expect(b.keys, expected);
        expect(b.imports, transfer == 'push' ? 1 : 2);
        expect(b.signal, isNull);
        final agreement = jsonDecode(b.preferences.values.single as String);
        expect(agreement['pending'], isNull);
        expect(agreement['revision'], 2);
        final after = await b.adapter.client.readProfile();
        failing = false;
        expect(
          await b.run(() => b.restart().reconcile()),
          ApiKeyPushResult.unchanged,
        );
        expect(b.secure, a.secure);
        await a.run(() => a.service.reconcile());
        expect(a.keys, expected);
        expect(await b.adapter.client.readProfile(), after);
      });
    }
  }

  for (final deleting in [false, true]) {
    test(
      'edit during equal enrollment reaches the other device (delete=$deleting)',
      () async {
        b.secure.clear();
        Future<void> edit() async {
          final lock = b.keyLock;
          if (lock != null) await lock.future;
          if (deleting) {
            b.keys.remove('api_key_openai');
          } else {
            b.keys['api_key_google'] = 'added';
          }
        }

        late Future<void> edited;
        var locked = false;
        when(() => b.storage.write(any(), any())).thenAnswer((call) async {
          locked = b.keyLock != null;
          edited = edit();
          b.secure[call.positionalArguments.first as String] =
              call.positionalArguments.last as String;
        });
        expect(
          await b.run(() => b.service.reconcile()),
          ApiKeyPushResult.unchanged,
        );
        await edited;
        expect(locked, isTrue);
        expect(b.signal, isNull);
        expect(
          await b.run(() => b.restart().reconcile()),
          ApiKeyPushResult.pushed,
        );
        expect(
          await a.run(() => a.service.reconcile()),
          ApiKeyPushResult.pulled,
        );
        expect(a.keys, b.keys);
        expect(a.keys.length, deleting ? 1 : 3);
      },
    );
  }

  for (final point in ['remote read', 'locked comparison']) {
    test(
      'loss before equal enrollment at $point retries without conflict',
      () async {
        final before = await b.adapter.client.readProfile();
        final preferences = Map.of(b.preferences);
        b.secure.clear();
        void loseStore() {
          b.keys.clear();
          b.secure.clear();
        }

        if (point == 'remote read') {
          b.adapter.beforeSelect = (_) => loseStore();
        } else {
          b.beforeCompare = loseStore;
        }
        expect(
          await b.run(() => b.service.reconcile()),
          ApiKeyPushResult.unchanged,
        );
        expect(b.signal, isNull);
        expect(b.preferences, preferences);
        expect(b.secure, isEmpty);
        expect(b.keys, isEmpty);
        b.adapter.beforeSelect = null;
        b.beforeCompare = null;
        expect(
          await b.run(() => b.restart().reconcile()),
          ApiKeyPushResult.pulled,
        );
        expect(b.keys, a.keys);
        expect(await b.adapter.client.readProfile(), before);
      },
    );
  }

  test('unreadable witness leaves a real deletion undecided', () async {
    final before = await b.adapter.client.readProfile();
    final preferences = Map.of(b.preferences);
    b.keys.clear();
    when(() => b.storage.read(any())).thenThrow(StateError('unreadable'));
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
    expect(lines.any((l) => l.contains('event=sync.push.failed')), isTrue);
    expect(b.keys, isEmpty);
    expect(b.preferences, preferences);
    expect(await b.adapter.client.readProfile(), before);
  });

  test(
    'account change during enrollment stops agreement after import',
    () async {
      b.secure.clear();
      b.keys.clear();
      var owner = 'rotation-account';
      when(() => b.auth.userId).thenAnswer((_) => owner);
      when(() => b.storage.write(any(), any())).thenAnswer((call) async {
        b.secure[call.positionalArguments.first as String] =
            call.positionalArguments.last as String;
        owner = 'another-account';
      });
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
      expect(lines.any((l) => l.contains('event=sync.push.failed')), isTrue);
      expect(b.keys, a.keys);
      expect(b.imports, 2);
      expect(
        jsonDecode(b.preferences.values.single as String)['pending'],
        isTrue,
      );
    },
  );

  test('normal push entry pulls remote rotation and exact deletions', () async {
    a.keys['api_key_openrouter'] = 'rotated';
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.pushApiKeys());
    expect(b.keys, a.keys);
    a.keys.remove('api_key_openai');
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.pullApiKeys());
    expect(b.keys, a.keys);
    a.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.pullApiKeys());
    expect(b.keys, isEmpty);
    await b.run(() => b.service.pushApiKeys());
    expect(await a.run(() => a.service.pullApiKeys()), isTrue);
    expect(a.keys, isEmpty);
  });

  test('equal offline edits converge without another revision', () async {
    a.keys = b.keys = {'api_key_openrouter': 'same'};
    await a.run(() => a.service.pushApiKeys());
    final before = await a.adapter.client.readProfile();
    expect(
      await b.run(() => b.service.reconcile()),
      ApiKeyPushResult.unchanged,
    );
    expect(await a.adapter.client.readProfile(), before);
  });

  test('CAS race preserves the winner and exposes conflict', () async {
    b.keys = {'api_key_openrouter': 'loser'};
    b.adapter.beforeUpdate = (_) async {
      await b.adapter.client.writeProfile({
        'api_keys_revision': 2,
        'encrypted_api_keys': null,
        'api_keys_nonce': null,
      });
    };
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.conflict);
    expect(b.signal, isNotNull);
    expect(
      (await b.adapter.client.readProfile())!['encrypted_api_keys'],
      isNull,
    );
    expect(b.keys, {'api_key_openrouter': 'loser'});
  });

  for (final deleting in [false, true]) {
    test('local edit during remote read survives (delete=$deleting)', () async {
      a.keys = {'api_key_openrouter': 'remote'};
      await a.run(() => a.service.pushApiKeys());
      b.adapter.beforeSelect = (_) {
        b.keys = deleting ? {} : {'api_key_openrouter': 'new-local'};
      };
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.conflict,
      );
      expect(b.keys, deleting ? isEmpty : {'api_key_openrouter': 'new-local'});
      expect(b.signal, isNotNull);
    });
  }

  test('local edit during CAS is never marked agreed', () async {
    b.keys = {'api_key_openrouter': 'submitted'};
    b.adapter.afterUpdate = (_) {
      b.keys = {'api_key_openrouter': 'later'};
    };
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.conflict);
    expect(b.keys, {'api_key_openrouter': 'later'});
    expect(
      jsonDecode(b.preferences.values.single as String)['pending'],
      isTrue,
    );
  });

  test(
    'timed-out CAS retains unfinished state and retries with a fresh read',
    () async {
      b.keys = {'api_key_google': 'local-edit'};
      final before = await b.adapter.client.readProfile();
      b.adapter.beforeUpdate = (_) => throw BoundedRemoteTimeout(
        eventId: 'sync.push.timed_out',
        budget: const Duration(seconds: 1),
        cause: TimeoutException('test deadline'),
      );
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.unknown,
      );
      expect(
        jsonDecode(b.preferences.values.single as String)['pending'],
        isTrue,
      );
      expect(await b.adapter.client.readProfile(), before);
      b.adapter.beforeUpdate = null;
      var reads = 0;
      b.adapter.beforeSelect = (_) => reads++;
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.conflict,
      );
      expect(reads, 1);
      expect(b.keys, {'api_key_google': 'local-edit'});
      expect(await b.adapter.client.readProfile(), before);
    },
  );

  test('overlapping calls serialize remote reads', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    var reads = 0;
    b.adapter.beforeSelect = (_) async {
      reads++;
      if (reads == 1) {
        entered.complete();
        await release.future;
      }
    };
    await b.run(() async {
      final first = b.service.reconcile();
      await entered.future;
      final second = b.service.reconcile();
      await Future<void>.delayed(Duration.zero);
      expect(reads, 1);
      release.complete();
      expect(await first, ApiKeyPushResult.unchanged);
      expect(await second, ApiKeyPushResult.unchanged);
    });
    expect(reads, 2);
  });

  test('storage failure never advances agreement', () async {
    a.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    final keys = Map.of(b.keys);
    b.failImport = true;
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
    expect(b.keys, keys);
    expect(
      jsonDecode(b.preferences.values.single as String)['pending'],
      isTrue,
    );
  });

  test(
    'interrupted first import cannot erase a later local deletion',
    () async {
      b.preferences.clear();
      b.secure.clear();
      b.keys.clear();
      b.failAgreement = true;
      expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
      expect(b.keys, a.keys);
      expect(b.secure, isEmpty);
      b.keys.clear();
      b.failAgreement = false;
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.conflict,
      );
      expect(b.keys, isEmpty);
    },
  );

  for (final deletedSide in ['local', 'remote']) {
    test('first conflict survives $deletedSide deletion and restart', () async {
      b.preferences.clear();
      b.keys = {'api_key_google': 'different'};
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.conflict,
      );
      if (deletedSide == 'local') {
        b.keys.clear();
      } else {
        a.keys.clear();
        await a.run(() => a.service.pushApiKeys());
      }
      final before = Map.of(b.keys);
      final remote = await b.adapter.client.readProfile();
      final restarted = b.restart();
      expect(
        await b.run(() => restarted.reconcile()),
        ApiKeyPushResult.conflict,
      );
      expect(b.keys, before);
      expect(await b.adapter.client.readProfile(), remote);
      expect(restarted.conflict, isNotNull);
    });
  }

  test('interrupted later import cannot undo a later local deletion', () async {
    a.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.pullApiKeys());
    a.keys = {'api_key_google': 'added'};
    await a.run(() => a.service.pushApiKeys());
    b.failAgreement = true;
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
    b.keys.clear();
    b.failAgreement = false;
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.conflict);
    expect(b.keys, isEmpty);
  });

  test('hash-only enrollment cannot overwrite another nonempty map', () async {
    b.preferences = {'api_key_sync_last_pushed_hash': 'legacy'};
    b.keys = {'api_key_openrouter': 'different'};
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.conflict);
  });

  test('legacy hash alone still restores a lost store', () async {
    b.secure.clear();
    b.preferences.clear();
    b.preferences[localDataPreferenceKey(
          LocalDataIdentity.authenticated('rotation-account'),
          'api_key_sync_last_pushed_hash',
        )] =
        'old-hash';
    b.keys.clear();
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pulled);
    expect(b.keys, a.keys);
  });

  test('first enrollment cannot resurrect a nonzero deletion', () async {
    a.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    b.preferences.clear();
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.conflict);
    expect(b.keys, isNotEmpty);
  });

  for (final malformed in ['half-null', 'decrypt', 'decrease']) {
    test('invalid remote $malformed is never treated as empty', () async {
      final before = Map.of(b.keys);
      await b.adapter.client.writeProfile(switch (malformed) {
        'half-null' => {'api_keys_nonce': null},
        'decrypt' => {
          'encrypted_api_keys': 'broken',
          'api_keys_nonce': 'broken',
        },
        _ => {'api_keys_revision': 0},
      });
      final result = await b.run(() => b.service.reconcile());
      expect(
        result,
        isIn([ApiKeyPushResult.failed, ApiKeyPushResult.conflict]),
      );
      expect(b.keys, before);
    });
  }

  for (final value in [
    'broken',
    '{"version":99}',
    '{"version":1,"pending":true}',
  ]) {
    test('corrupt or interrupted agreement requires review: $value', () async {
      b.preferences.updateAll(
        (key, old) => key.endsWith('api_key_sync_agreement_v1') ? value : old,
      );
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.conflict,
      );
      expect(b.signal, isNotNull);
    });
  }

  test('new generation never reuses the old agreement', () async {
    await b.adapter.client.writeProfile({'reset_generation': 1});
    when(() => b.auth.getStoredResetGeneration()).thenAnswer((_) async => 1);
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
  });

  test('same-content re-encryption is not a user conflict', () async {
    final profile = (await b.adapter.client.readProfile())!;
    await b.adapter.client.writeProfile({
      'api_keys_revision': (profile['api_keys_revision'] as int) + 1,
    });
    b.keys = {'api_key_openrouter': 'new-local'};
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pushed);
  });

  for (final mode in ['pull-only', 'disabled', 'not-ready', 'read-only']) {
    test('$mode never uploads', () async {
      b.keys = {'api_key_openrouter': 'local'};
      final before = await b.adapter.client.readProfile();
      if (mode == 'disabled') {
        when(() => b.auth.isSyncEnabled()).thenAnswer((_) async => false);
      }
      if (mode == 'not-ready') {
        when(
          () => b.auth.ensureCurrentResetGeneration(),
        ).thenAnswer((_) async => false);
      }
      if (mode == 'read-only') b.canWrite = false;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final outcome = await b.run(
        () => captureApiKeySyncOutcome(
          () => b.service.reconcile(pullOnly: mode == 'pull-only'),
        ),
      );
      expect(outcome.outcome, ApiKeyPushResult.blocked);
      final reason = switch (mode) {
        'disabled' => 'device_sync_disabled',
        'not-ready' => 'generation_not_current',
        'read-only' => 'write_denied',
        _ => 'pull_only',
      };
      expect(outcome.blockedReason, reason);
      final blocked = lines.singleWhere(
        (line) => line.contains('event=sync.push.blocked'),
      );
      expect(blocked, contains('apiKeyBlockedReason=$reason'));
      expect(blocked, isNot(contains('rotation-account')));
      expect(blocked, isNot(contains('api_key_openrouter')));

      expect(await b.adapter.client.readProfile(), before);
    });
  }

  for (final reason in [
    'no_encryption_key',
    'generation_missing',
    'generation_changed',
  ]) {
    test('$reason carries refusal evidence', () async {
      if (reason == 'no_encryption_key') await b.encryption.clearKey();
      if (reason == 'generation_missing') {
        when(
          () => b.auth.getStoredResetGeneration(),
        ).thenAnswer((_) async => null);
      }
      if (reason == 'generation_changed') {
        var reads = 0;
        when(
          () => b.auth.getStoredResetGeneration(),
        ).thenAnswer((_) async => reads++ == 0 ? 0 : 1);
      }
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final outcome = await b.run(
        () => captureApiKeySyncOutcome(b.service.reconcile),
      );
      expect(outcome.outcome, ApiKeyPushResult.blocked);
      expect(outcome.blockedReason, reason);
      expect(
        lines.singleWhere((line) => line.contains('event=sync.push.blocked')),
        contains('apiKeyBlockedReason=$reason'),
      );
    });
  }

  for (final checkpoint in [2, 3, 4]) {
    test(
      'device disabled at checkpoint $checkpoint retains its reason',
      () async {
        b.keys = {'api_key_openrouter': 'PRIVATE_late_local_key'};
        var checks = 0;
        when(
          () => b.auth.isSyncEnabled(),
        ).thenAnswer((_) async => ++checks < checkpoint);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await b.run(
          () => captureApiKeySyncOutcome(b.service.reconcile),
        );
        expect(result.outcome, ApiKeyPushResult.blocked);
        expect(result.blockedReason, 'device_sync_disabled');
        final blocked = lines.singleWhere(
          (line) => line.contains('event=sync.push.blocked'),
        );
        expect(blocked, contains('apiKeyBlockedReason=device_sync_disabled'));
        expect(blocked, isNot(contains('PRIVATE_')));
      },
    );
  }

  test('serialized callers keep separate refusal evidence', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    var checks = 0;
    when(() => b.auth.isSyncEnabled()).thenAnswer((_) async {
      if (++checks == 1) {
        entered.complete();
        await release.future;
        return false;
      }
      return true;
    });
    when(
      () => b.auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => false);
    final first = captureApiKeySyncOutcome(b.service.reconcile);
    await entered.future;
    final second = captureApiKeySyncOutcome(b.service.reconcile);
    release.complete();
    expect((await first).blockedReason, 'device_sync_disabled');
    expect((await second).blockedReason, 'generation_not_current');
  });

  test('unchanged empty maps do not bump revisions', () async {
    a.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.pullApiKeys());
    final profile = await b.adapter.client.readProfile();
    for (var i = 0; i < 3; i++) {
      expect(
        await b.run(() => b.service.pushApiKeysWithResult(force: true)),
        ApiKeyPushResult.unchanged,
      );
    }
    expect(await b.adapter.client.readProfile(), profile);
  });

  for (final choice in ApiKeyConflictChoice.values) {
    test(
      'reviewed $choice replaces exactly and clears only this conflict',
      () async {
        a.keys = {'api_key_openrouter': 'remote'};
        b.keys.clear();
        await a.run(() => a.service.pushApiKeys());
        await b.run(() => b.service.reconcile());
        final review = b.service.conflict!;
        final result = await b.run(
          () => b.service.resolveConflict(review, choice),
        );
        expect(
          result,
          choice == ApiKeyConflictChoice.local
              ? ApiKeyPushResult.pushed
              : ApiKeyPushResult.pulled,
        );
        expect(b.signal, isNull);
        await a.run(() => a.service.pullApiKeys());
        expect(a.keys, b.keys);
        expect(
          b.keys,
          choice == ApiKeyConflictChoice.local
              ? isEmpty
              : {'api_key_openrouter': 'remote'},
        );
      },
    );
  }

  for (final side in ['local', 'remote']) {
    test('review does not authorize a later $side edit', () async {
      a.keys = {'api_key_openrouter': 'remote'};
      b.keys.clear();
      await a.run(() => a.service.pushApiKeys());
      await b.run(() => b.service.reconcile());
      final review = b.service.conflict!;
      if (side == 'local') {
        b.keys = {'api_key_google': 'later-local'};
      } else {
        a.keys = {'api_key_google': 'later-remote'};
        await a.run(() => a.service.pushApiKeys());
      }
      final before = Map.of(b.keys);
      expect(
        await b.run(
          () => b.service.resolveConflict(review, ApiKeyConflictChoice.remote),
        ),
        ApiKeyPushResult.conflict,
      );
      expect(b.keys, before);
      expect(b.signal, isNotNull);
    });
  }

  for (final mode in ['rotation', 'conflict', 'lost store']) {
    test(
      'normal settings sync reconciles keys and preserves conflict signal ($mode)',
      () async {
        final settings = _Settings();
        when(
          () => settings.pullModelSettings(),
        ).thenThrow(StateError('other settings test boundary'));
        final container = ProviderContainer(
          overrides: [
            settingsSyncServiceProvider.overrideWithValue(settings),
            apiKeySyncServiceProvider.overrideWithValue(b.service),
            syncAccessProvider.overrideWithValue(true),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: LocalDataIdentity.authenticated('rotation-account'),
                currentSupabaseUserId: () => 'rotation-account',
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        b.publish = (value) =>
            container.read(apiKeySyncConflictProvider.notifier).state = value;
        a.keys = {'api_key_google': 'remote'};
        await a.run(() => a.service.pushApiKeys());
        final conflict = mode == 'conflict';
        if (mode == 'lost store') b.secure.clear();
        if (conflict || mode == 'lost store') b.keys.clear();
        await b.run(
          () => container
              .read(settingsSyncOrchestratorProvider)
              .syncAllSettings(),
        );
        verify(() => settings.pullModelSettings()).called(1);
        if (conflict) {
          expect(container.read(apiKeySyncConflictProvider), isNotNull);
          expect(b.keys, isEmpty);
        } else {
          expect(b.keys, a.keys);
          expect(b.imports, 2);
          expect(container.read(apiKeySyncConflictProvider), isNull);
        }
      },
    );
  }

  test('a restart recreates conflict from the persisted agreement', () async {
    a.keys = {'api_key_google': 'remote'};
    b.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.reconcile());
    final restarted = b.restart();
    expect(restarted.conflict, isNull);
    expect(await b.run(() => restarted.reconcile()), ApiKeyPushResult.conflict);
    expect(restarted.conflict!.localProviders, isEmpty);
    expect(restarted.conflict!.remoteProviders, {'api_key_google'});
  });

  test('account switch clears the observable conflict', () async {
    a.keys = {'api_key_google': 'remote'};
    b.keys.clear();
    await a.run(() => a.service.pushApiKeys());
    await b.run(() => b.service.reconcile());
    SyncIdentityGuard guard(String user) => SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated(user),
      currentSupabaseUserId: () => user,
    );
    final container = ProviderContainer(
      overrides: [
        syncIdentityGuardProvider.overrideWithValue(guard('rotation-account')),
      ],
    );
    addTearDown(container.dispose);
    container.listen(apiKeySyncConflictProvider, (_, _) {});
    final publish = container
        .read(apiKeySyncConflictProvider.notifier)
        .publisher;
    publish(b.signal);
    expect(container.read(apiKeySyncConflictProvider), isNotNull);
    container.updateOverrides([
      syncIdentityGuardProvider.overrideWithValue(guard('another-account')),
    ]);
    await container.pump();
    expect(container.read(apiKeySyncConflictProvider), isNull);
    // A retired service can finish after the new account has reset its signal.
    expect(() => publish(b.signal), throwsStateError);
    expect(container.read(apiKeySyncConflictProvider), isNull);
    container.read(apiKeySyncConflictProvider.notifier).publisher(b.signal);
    expect(container.read(apiKeySyncConflictProvider), isNotNull);
  });

  test(
    'structured fingerprints distinguish delimiter-containing keys',
    () async {
      a.keys = {
        'api_key_google': 'x|api_key_openai:y',
        'api_key_openrouter': 'z',
      };
      await a.run(() => a.service.pushApiKeys());
      await b.run(() => b.service.pullApiKeys());
      b.keys = {
        'api_key_google': 'x',
        'api_key_openai': 'y',
        'api_key_openrouter': 'z',
      };
      expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pushed);
      await a.run(() => a.service.pullApiKeys());
      expect(a.keys, b.keys);
    },
  );

  test(
    'identical maps establish a first agreement despite a legacy hash',
    () async {
      b.preferences.clear();
      b.preferences[localDataPreferenceKey(
            LocalDataIdentity.authenticated('rotation-account'),
            'api_key_sync_last_pushed_hash',
          )] =
          'legacy';
      final before = await b.adapter.client.readProfile();
      expect(
        await b.run(() => b.service.reconcile()),
        ApiKeyPushResult.unchanged,
      );
      expect(await b.adapter.client.readProfile(), before);
      expect(
        b.preferences.keys.any(
          (key) => key.endsWith('api_key_sync_agreement_v1'),
        ),
        isTrue,
      );
    },
  );

  test('empty revision-zero enrollment stays empty without a write', () async {
    await b.adapter.client.writeProfile({
      'api_keys_revision': 0,
      'encrypted_api_keys': null,
      'api_keys_nonce': null,
    });
    b.preferences.clear();
    b.keys.clear();
    expect(
      await b.run(() => b.service.reconcile()),
      ApiKeyPushResult.unchanged,
    );
    expect((await b.adapter.client.readProfile())!['api_keys_revision'], 0);
  });

  test('an encrypted empty map removes all local keys', () async {
    final empty = await b.encryption.encryptApiKeys(
      {},
      context: SyncCiphertextContext(
        ownerUserId: 'rotation-account',
        recordType: 'user_sync_profiles.encrypted_api_keys',
        recordId: 'rotation-account',
        revision: 2,
      ),
    );
    await b.adapter.client.writeProfile({
      'api_keys_revision': 2,
      'encrypted_api_keys': empty.encryptedContent,
      'api_keys_nonce': empty.nonce,
    });
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.pulled);
    expect(b.keys, isEmpty);
  });

  test('missing profile preserves local keys and agreement', () async {
    b.adapter.ciphertextMigrationStatus = 'ready';
    final before = Map.of(b.preferences);
    final keys = Map.of(b.keys);
    expect(await b.run(() => b.service.reconcile()), ApiKeyPushResult.failed);
    expect(b.preferences, before);
    expect(b.keys, keys);
  });

  test('agreement preferences contain no secret values', () async {
    final encoded = jsonEncode(b.preferences);
    expect(encoded, isNot(contains('original')));
    expect(encoded, isNot(contains('second')));
  });

  for (final entry in ['push', 'pull', 'force']) {
    for (final edits in [
      'rotation/rotation',
      'rotation/delete',
      'delete/rotation',
    ]) {
      test(
        'offline $edits through $entry keeps both edits for review',
        () async {
          if (edits.startsWith('delete')) {
            a.keys.clear();
          } else {
            a.keys['api_key_openrouter'] = 'device-a';
          }
          if (edits.endsWith('delete')) {
            b.keys.clear();
          } else {
            b.keys['api_key_openrouter'] = 'device-b';
          }
          final savedB = Map.of(b.keys);
          await a.run(() => a.service.pushApiKeys());
          final result = await b.run(
            () => entry == 'pull'
                ? b.service.pullApiKeys()
                : b.service.pushApiKeys(force: entry == 'force'),
          );
          expect(result, isFalse);
          expect(b.keys, savedB);
          await a.run(() => a.service.pullApiKeys());
          expect(
            a.keys['api_key_openrouter'],
            edits.startsWith('delete') ? isNull : 'device-a',
          );
        },
      );
    }
  }
}
