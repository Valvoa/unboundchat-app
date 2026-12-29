// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// Use the plugin's method-channel adapter with Flutter's test messenger.
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';
import 'package:unboundchat/core/config/guest_admission_config.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/storage/shared_secure_storage.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../services/byoc/provider_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  keyAvailabilityTests();

  test('Guest admission build switch defaults off', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(kGuestAdmissionEnabled, isFalse);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(guestAdmissionEnabledProvider), isFalse);
    expect(
      logs.any(
        (line) =>
            line.contains('operation=guest_admission_config') &&
            line.contains('enabled=false'),
      ),
      isTrue,
    );
  });

  test(
    'default-off Guest gate hides setup and sends no admission request',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = FixtureAdapter(
        (_) => reply({'error': 'guest_admission_disabled'}, status: 403),
      );
      final container = ProviderContainer(
        overrides: [
          byocReleasePinsProvider.overrideWithValue(
            ByocReleasePins(
              connectorVersion: '1.2.3',
              connectorSha256: 'a' * 64,
              hermesCommit: 'b' * 40,
            ),
          ),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://mailbox.example'),
          ),
          bootMailboxFactoryProvider.overrideWithValue(
            (token, admission) =>
                ByocBootMailbox(token, admission: admission, adapter: adapter),
          ),
          guestAdmissionEnabledProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      // Materialize the stable key independently: having it must not enable entry.
      await container.read(bootAdmissionProvider).keys.loadOrCreate();
      expect(
        await container.read(bootAdmissionKeyAvailableProvider.future),
        isFalse,
      );
      expect(container.read(byocEntryPinsProvider), isNull);
      expect(
        () => container.read(byocSetupBindingsProvider),
        throwsA(anything),
      );
      final subscription = container.listen(
        manualPairingControllerProvider(null),
        (_, _) {},
      );
      addTearDown(subscription.close);
      await subscription.read().start();
      expect(
        (subscription.read().state as ManualPairingFailed).code,
        'guest_admission_disabled',
      );
      expect(adapter.requests, isEmpty);
      expect(
        logs.any(
          (line) =>
              line.contains('operation=manual_pairing') &&
              line.contains('errorCode=guest_admission_disabled'),
        ),
        isTrue,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('operation=byoc_bindings') &&
              line.contains('errorCode=guest_admission_disabled'),
        ),
        isTrue,
      );
    },
  );

  for (final guest in [true, false]) {
    test(
      'manual pairing distinguishes ${guest ? 'missing device proof' : 'missing account authentication'}',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final auth = MockSyncAuthService();
        when(() => auth.ensureValidToken()).thenAnswer((_) async => false);
        final adapter = FixtureAdapter(
          (_) => throw StateError('Must not send unauthenticated requests'),
        );
        final container = ProviderContainer(
          overrides: [
            guestAdmissionEnabledProvider.overrideWithValue(true),
            bootAdmissionKeyAvailableProvider.overrideWith((_) async => false),
            syncAuthProvider.overrideWithValue(auth),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://mailbox.example'),
            ),
            bootMailboxFactoryProvider.overrideWithValue(
              (token, admission) => ByocBootMailbox(
                token,
                admission: admission,
                adapter: adapter,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        if (!guest) {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('account-a'));
        }
        container
            .read(localDataPartitionAccessProvider.notifier)
            .setAccess(LocalDataPartitionAccess.ready);
        final controller = container.read(
          manualPairingControllerProvider(null),
        );
        await controller.start();
        final code = guest ? 'boot_proof_invalid' : 'boot_unauthenticated';
        expect((controller.state as ManualPairingFailed).code, code);
        expect(adapter.requests, isEmpty);
        expect(
          logs.any(
            (line) =>
                line.contains('operation=manual_pairing') &&
                line.contains('errorCode=$code'),
          ),
          isTrue,
        );
      },
    );
  }

  for (final enabled in [false, true]) {
    for (final keyReady in [false, true]) {
      test(
        'Guest entry requires flag $enabled and key readiness $keyReady',
        () async {
          final pins = ByocReleasePins(
            connectorVersion: '1.2.3',
            connectorSha256: 'a' * 64,
            hermesCommit: 'b' * 40,
          );
          final container = ProviderContainer(
            overrides: [
              guestAdmissionEnabledProvider.overrideWithValue(enabled),
              bootAdmissionKeyAvailableProvider.overrideWith(
                (_) async => keyReady,
              ),
              byocReleasePinsProvider.overrideWithValue(pins),
              hermesRelayBaseUriProvider.overrideWithValue(
                Uri.parse('https://mailbox.example'),
              ),
            ],
          );
          addTearDown(container.dispose);
          container
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          await container.read(bootAdmissionKeyAvailableProvider.future);
          expect(
            container.read(byocEntryPinsProvider),
            enabled && keyReady ? same(pins) : isNull,
          );
        },
      );
    }
    test('account setup remains available with Guest flag $enabled', () async {
      final pins = ByocReleasePins(
        connectorVersion: '1.2.3',
        connectorSha256: 'a' * 64,
        hermesCommit: 'b' * 40,
      );
      BootAdmission? signer;
      Future<String?> Function()? token;
      final container = ProviderContainer(
        overrides: [
          guestAdmissionEnabledProvider.overrideWithValue(enabled),
          bootAdmissionKeyAvailableProvider.overrideWith(
            (_) => throw StateError('Account must not read Guest readiness'),
          ),
          byocReleasePinsProvider.overrideWithValue(pins),
          byocAccountTokenProvider.overrideWithValue(
            () async => 'account-token-canary',
          ),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://mailbox.example'),
          ),
          bootMailboxFactoryProvider.overrideWithValue((
            accountToken,
            admission,
          ) {
            token = accountToken;
            signer = admission;
            return ByocBootMailbox(accountToken, admission: admission);
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account-a'));
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      expect(container.read(byocEntryPinsProvider), same(pins));
      container.read(byocSetupBindingsProvider);
      expect(signer, isNull);
      expect(await token!(), 'account-token-canary');
    });
  }
}

void keyAvailabilityTests() {
  group('Guest key availability with protected storage', () {
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    const guest = LocalDataIdentity.guest();
    final origin = Uri.parse('https://mailbox.example');
    late List<String> logs;
    late DateTime now;
    late String? stored;
    late String? lastRead;
    late Object? readFault;
    late bool hideOnNextRead;
    late int writes;
    late int deletes;
    late SharedSecureStorage storage;

    DeviceKeyStore keys({bool reader = false}) => reader
        ? DeviceKeyStore.reader(
            identity: guest,
            storage: storage,
            now: () => now,
          )
        : DeviceKeyStore(identity: guest, storage: storage, now: () => now);

    setUp(() {
      logs = [];
      now = DateTime.utc(2026, 10, 20);
      stored = null;
      lastRead = null;
      readFault = null;
      hideOnNextRead = false;
      writes = 0;
      deletes = 0;
      storage = SharedSecureStorage(
        iOptions: DeviceKeyStore.platformStorage.iOptions,
      );
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final platform = FlutterSecureStoragePlatform.instance;
      FlutterSecureStoragePlatform.instance =
          MethodChannelFlutterSecureStorage();
      addTearDown(() => FlutterSecureStoragePlatform.instance = platform);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler(channel.name, (message) {
        final call = channel.codec.decodeMethodCall(message);
        final arguments = call.arguments as Map<Object?, Object?>;
        expect(arguments['key'], 'e2e_device_keys_v1');
        Object? value;
        switch (call.method) {
          case 'read':
            final fault = readFault;
            readFault = null;
            if (fault is PlatformException) {
              return Future.value(
                channel.codec.encodeErrorEnvelope(code: fault.code),
              );
            }
            // A raw messenger handler preserves a Dart timeout.
            if (fault != null) throw fault;
            lastRead = hideOnNextRead ? null : stored;
            value = lastRead;
            hideOnNextRead = false;
          case 'write':
            writes++;
            stored = arguments['value'] as String;
          case 'delete':
            deletes++;
            stored = null;
          default:
            fail('Unexpected storage call: ${call.method}');
        }
        return Future.value(channel.codec.encodeSuccessEnvelope(value));
      });
      addTearDown(() => messenger.setMockMessageHandler(channel.name, null));
    });

    ProviderContainer availability(DeviceKeyStore Function() open) {
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          guestAdmissionEnabledProvider.overrideWithValue(true),
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          bootAdmissionProvider.overrideWith(
            (_) => BootAdmission(keys: open(), origin: origin),
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      return container;
    }

    void expectEvents({
      required String storageOutcome,
      String? storageCode,
      required bool admitted,
      String? admissionCode,
      int reads = 1,
    }) {
      expect(
        logs.where(
          (line) => line.contains('event=storage.secure_storage_read.started'),
        ),
        hasLength(reads),
      );
      final terminal = logs.where(
        (line) =>
            line.contains('event=storage.secure_storage_read.') &&
            !line.contains('event=storage.secure_storage_read.started'),
      );
      expect(terminal, hasLength(reads));
      for (final line in terminal) {
        expect(
          line,
          contains('event=storage.secure_storage_read.$storageOutcome'),
        );
        expect(line, contains('operation=read'));
        expect(line, contains('slotKind=device_keys'));
        if (storageCode != null) {
          expect(line, contains('errorCode=$storageCode'));
        }
      }
      final admission = logs.where(
        (line) => line.contains('event=api.boot_admission.'),
      );
      expect(admission, hasLength(2));
      expect(admission.first, contains('event=api.boot_admission.started'));
      final operationId = RegExp(
        r'operationId=\S+',
      ).stringMatch(admission.first);
      expect(operationId, isNotNull);
      expect(admission.last, contains(operationId!));
      expect(
        admission.last,
        contains('event=api.boot_admission.${admitted ? 'ok' : 'failed'}'),
      );
      if (!admitted) {
        expect(
          admissionCode,
          isNotNull,
          reason: 'Failed admission requires an error code',
        );
        expect(admission.last, contains('reason=key_load'));
        expect(admission.last, contains('errorCode=$admissionCode'));
      }
    }

    for (final timeout in [false, true]) {
      test(
        '${timeout ? 'timeout' : 'platform fault'} followed by absence keeps Guest blocked',
        () async {
          await keys().loadOrCreate();
          final original = stored;
          writes = 0;
          logs.clear();
          final container = availability(keys);
          readFault = timeout
              ? TimeoutException('test read')
              : PlatformException(code: 'test_read');
          final unavailable = throwsA(isA<DeviceKeyStoreException>());
          await expectLater(
            container.read(bootAdmissionKeyAvailableProvider.future),
            unavailable,
          );
          expectEvents(
            storageOutcome: timeout ? 'timed_out' : 'failed',
            storageCode: timeout
                ? 'secure_storage_read_timed_out'
                : 'secure_storage_read_failed',
            admitted: false,
            admissionCode: timeout
                ? 'secure_storage_read_timed_out'
                : 'secure_storage_read_failed',
          );
          expect((writes, deletes), (0, 0));
          logs.clear();
          hideOnNextRead = true;
          container.invalidate(bootAdmissionProvider);
          final outcome = await container
              .refresh(bootAdmissionKeyAvailableProvider.future)
              .then<Object>((ready) => ready, onError: (Object error) => error);
          expect(
            (writes, deletes, outcome is DeviceKeyStoreException),
            (0, 0, true),
            reason:
                'Retry settled as ${outcome is bool ? outcome : outcome.runtimeType}',
          );
          expect(stored == original, isTrue);
          expectEvents(
            storageOutcome: 'ok',
            admitted: false,
            admissionCode: 'secure_storage_read_failed',
          );
        },
      );
    }

    test(
      'a valid Guest record recovers without pruning expired grace',
      () async {
        final store = keys();
        await store.loadOrCreate();
        await store.rotateEncryptionKey();
        final original = stored;
        now = now.add(const Duration(days: 1));
        writes = 0;
        logs.clear();
        final container = availability(keys);
        readFault = PlatformException(code: 'test_read');
        await expectLater(
          container.read(bootAdmissionKeyAvailableProvider.future),
          throwsA(isA<DeviceKeyStoreException>()),
        );
        expectEvents(
          storageOutcome: 'failed',
          storageCode: 'secure_storage_read_failed',
          admitted: false,
          admissionCode: 'secure_storage_read_failed',
        );
        logs.clear();
        expect(
          await container.refresh(bootAdmissionKeyAvailableProvider.future),
          isTrue,
        );
        expect((writes, deletes), (0, 0));
        expect(stored == original, isTrue);
        expectEvents(storageOutcome: 'ok', admitted: true);
      },
    );

    test(
      'first-run Guest availability creates one readable identity',
      () async {
        final container = availability(keys);
        expect(
          await container.read(bootAdmissionKeyAvailableProvider.future),
          isTrue,
        );
        expect((writes, deletes), (1, 0));
        expect(stored, isNotNull);
        expect(lastRead == stored, isTrue);
        expectEvents(storageOutcome: 'ok', admitted: true, reads: 2);
      },
    );

    test(
      'first-run Guest creation returns the persisted public keys',
      () async {
        final container = availability(keys);
        final first = await container
            .read(bootAdmissionProvider)
            .keys
            .loadOrCreate();
        final readback = await keys(reader: true).publicKeys();
        expect(readback.signingKey, first.signingKey);
        expect(readback.encryptionKey, first.encryptionKey);
        expect((writes, deletes), (1, 0));
      },
    );
  });
}
