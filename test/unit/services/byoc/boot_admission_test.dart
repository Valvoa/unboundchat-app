// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// Use the plugin's method-channel adapter with Flutter's test messenger.
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/storage/shared_secure_storage.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

import 'provider_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  crossLanguageTests();
  failureTests();
  storageRecoveryTests();

  test(
    'proof binds exact UTF-8 bytes and destination using device identity',
    () async {
      final keys = DeviceKeyStore(identity: const LocalDataIdentity.guest());
      final admission = BootAdmission(
        keys: keys,
        origin: Uri.parse('https://mailbox.example'),
        now: () => 1700000000000,
        nonce: () => List.filled(16, 7),
      );
      const url = 'https://mailbox.example/e2e/v1?binding=gw-one';
      final body = utf8.encode('{"body":"č"}');
      final header = await admission.proof(url, body);
      final proof = protocolMap(
        parseCanonical(base64Url.decode(base64Url.normalize(header))),
      );
      expect(header, isNot(contains('=')));
      expect(header.length, lessThanOrEqualTo(4096));
      expect(proof['url'], url);
      expect(proof['method'], 'POST');
      expect(proof['body_sha256'], hex(await sha256(body)));
      expect(proof['time'], 1700000000000);
      expect(proof['nonce'], '07' * 16);
      expect(
        proof['admission_key'],
        hex((await keys.publicKeys()).signingKey.bytes),
      );
      final unsigned = Map<String, dynamic>.of(proof)..remove('signature');
      expect(
        await verifySignature(proof['admission_key'], [
          ...domain('boot-admission'),
          ...canonical(unsigned),
        ], proof['signature']),
        isTrue,
      );
    },
  );

  test(
    'Guest grant and reserve attach proof without touching bearer',
    () async {
      final keys = DeviceKeyStore(identity: const LocalDataIdentity.guest());
      final adapter = FixtureAdapter((_) => reply({'type': 'reserved'}));
      final mailbox = ByocBootMailbox(
        () async => null,
        admission: BootAdmission(
          keys: keys,
          origin: Uri.parse('https://mailbox.example'),
        ),
        adapter: adapter,
      );
      addTearDown(mailbox.retire);
      for (final binding in ['gw-one', 'gw-two']) {
        await mailbox.request(
          'wss://mailbox.example/e2e/v1',
          binding,
          'grant',
          {'setup': 'fake'},
        );
        await mailbox.request(
          'wss://mailbox.example/e2e/v1',
          binding,
          'reserve',
          {'setup': 'fake'},
        );
      }
      final proofs = adapter.requests.map((r) {
        expect(r.headers.containsKey('authorization'), isFalse);
        return protocolMap(
          parseCanonical(
            base64Url.decode(
              base64Url.normalize(r.headers['X-Unbound-Boot-Proof'] as String),
            ),
          ),
        );
      }).toList();
      expect(proofs.map((p) => p['admission_key']).toSet(), hasLength(1));
      expect(proofs.map((p) => p['nonce']).toSet(), hasLength(4));
      for (var i = 0; i < proofs.length; i++) {
        expect(proofs[i]['url'], adapter.requests[i].uri.toString());
        expect(
          proofs[i]['body_sha256'],
          hex(await sha256(utf8.encode(adapter.requests[i].data as String))),
        );
      }
    },
  );
}

void storageRecoveryTests() {
  for (final laterAbsent in [false, true]) {
    test(
      laterAbsent
          ? 'a recovered proof keeps later absence blocked before transport'
          : 'proof after a storage fault signs with the original identity without pruning',
      () async {
        const channel = MethodChannel(
          'plugins.it_nomads.com/flutter_secure_storage',
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final platform = FlutterSecureStoragePlatform.instance;
        FlutterSecureStoragePlatform.instance =
            MethodChannelFlutterSecureStorage();
        addTearDown(() => FlutterSecureStoragePlatform.instance = platform);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        String? stored;
        var failNextRead = false;
        var hideRecord = false;
        var writes = 0;
        var deletes = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect((call.arguments as Map)['key'], 'e2e_device_keys_v1');
          switch (call.method) {
            case 'read':
              if (failNextRead) {
                failNextRead = false;
                throw PlatformException(
                  code: 'test_read',
                  message: 'test detail',
                );
              }
              if (hideRecord) {
                hideRecord = false;
                return null;
              }
              return stored;
            case 'write':
              writes++;
              stored = (call.arguments as Map)['value'] as String;
              return null;
            case 'delete':
              deletes++;
              stored = null;
              return null;
            default:
              fail('Unexpected storage call: ${call.method}');
          }
        });
        var now = DateTime.utc(2026, 10, 20);
        final keys = DeviceKeyStore(
          identity: const LocalDataIdentity.guest(),
          storage: SharedSecureStorage(
            iOptions: DeviceKeyStore.platformStorage.iOptions,
          ),
          now: () => now,
        );
        final original = await keys.loadOrCreate();
        await keys.rotateEncryptionKey();
        final rotatedRecord = stored;
        now = now.add(const Duration(days: 1));
        writes = 0;
        deletes = 0;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final admission = BootAdmission(
          keys: keys,
          origin: Uri.parse('https://mailbox.example'),
          now: () => now.millisecondsSinceEpoch,
          nonce: () => List.filled(16, 7),
        );
        const url = 'https://mailbox.example/e2e/v1';
        final unavailable = throwsA(
          isA<DeviceKeyStoreException>().having(
            (error) => error.errorCode,
            'errorCode',
            'secure_storage_read_failed',
          ),
        );
        failNextRead = true;
        await expectLater(admission.proof(url, []), unavailable);
        expect((writes, deletes), (0, 0));
        expect(
          lines.join(),
          contains('event=storage.secure_storage_read.failed'),
        );
        expect(lines.join(), contains('errorCode=secure_storage_read_failed'));
        final failed = lines.singleWhere(
          (line) => line.contains('event=api.boot_admission.failed'),
        );
        expect(failed, contains('reason=key_load'));
        expect(failed, contains('errorCode=secure_storage_read_failed'));
        expect(lines.join(), isNot(contains('test detail')));
        lines.clear();

        await expectOriginalSigner(await admission.proof(url, []), original);
        expect(lines.join(), contains('event=api.boot_admission.started'));
        expect(lines.join(), contains('event=api.boot_admission.ok'));
        final recoveredReads = lines
            .where(
              (line) => line.contains('event=storage.secure_storage_read.ok'),
            )
            .length;
        final recoveryMutations = (writes, deletes);
        if (laterAbsent) {
          lines.clear();
          hideRecord = true;
          await expectBlockedMailbox(admission, unavailable, lines);
          expect((writes, deletes), recoveryMutations);
        }
        expect(recoveryMutations, (0, 0));
        expect(recoveredReads, 2);
        expect(stored == rotatedRecord, isTrue);
      },
    );
  }
}

Future<void> expectOriginalSigner(
  String header,
  DevicePublicKeys original,
) async {
  final proof = protocolMap(
    parseCanonical(base64Url.decode(base64Url.normalize(header))),
  );
  final signer = hex(original.signingKey.bytes);
  expect(proof['admission_key'], signer);
  final unsigned = Map<String, dynamic>.of(proof)..remove('signature');
  expect(
    await verifySignature(signer, [
      ...domain('boot-admission'),
      ...canonical(unsigned),
    ], proof['signature']),
    isTrue,
  );
}

Future<void> expectBlockedMailbox(
  BootAdmission admission,
  Matcher unavailable,
  List<String> lines,
) async {
  final adapter = FixtureAdapter((_) => reply({'type': 'reserved'}));
  final mailbox = ByocBootMailbox(
    () async => null,
    admission: admission,
    adapter: adapter,
  );
  addTearDown(mailbox.retire);
  await expectLater(
    mailbox.request('wss://mailbox.example/e2e/v1', 'gw-test', 'reserve', {}),
    unavailable,
  );
  expect(adapter.requests, isEmpty);
  final blocked = lines.singleWhere(
    (line) => line.contains('event=api.boot_mailbox.failed'),
  );
  expect(blocked, contains('reason=key_load'));
  expect(blocked, contains('errorCode=secure_storage_read_failed'));
  expect(lines.join(), contains('event=storage.secure_storage_read.ok'));
  expect(
    lines.join(),
    isNot(contains('event=storage.secure_storage_read.failed')),
  );
}

void crossLanguageTests() {
  test('Dart proof verifies with TS reference; mutations fail', () async {
    // Fixed fixture seeds: the expected header digest was generated by TS.
    FlutterSecureStorage.setMockInitialValues({
      'e2e_device_keys_v1': jsonEncode({
        'v': 1,
        'signing': base64Encode(List.generate(32, (i) => i)),
        'encryption': base64Encode(List.generate(32, (i) => 31 - i)),
      }),
    });
    final admission = BootAdmission(
      keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
      origin: Uri.parse('https://mailbox.example'),
      now: () => 1700000000000,
      nonce: () => List.generate(16, (i) => i),
    );
    const url = 'https://mailbox.example/e2e/v1?binding=gw-vector';
    final body = canonical({
      'operation': 'grant',
      'body': {'text': 'č😀'},
    });
    final header = await admission.proof(url, body);
    expect(
      hex(await sha256(utf8.encode(header))),
      'c28504de2d4fd614191cfb02d52c8626cd8efe3ee4bd674114e7b94d7b56884d',
    );
    final directory = await Directory.systemTemp.createTemp(
      'boot-admission-vector-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final reference = File(
      'protocol/reference/ts/crypto.ts',
    ).absolute.uri.toString();
    final script = File('${directory.path}/verify.ts');
    await script.writeAsString('''
import {C, cat, utf8, unhex, verify, sha, hex} from ${jsonEncode(reference)};
const domain = (label) => utf8('UnboundChat/e2e_v1/' + label + '\\0');
const vector = JSON.parse(await Bun.file(process.argv[2]).text());
const proof = JSON.parse(Buffer.from(vector.header, 'base64url').toString('utf8'));
if (Buffer.from(C(proof)).toString('base64url') !== vector.header) throw Error('canonical');
const {signature, ...unsigned} = proof;
if (proof.url !== vector.url || proof.body_sha256 !== hex(await sha(Buffer.from(vector.body, 'base64')))) throw Error('request');
if (!await verify(unhex(proof.admission_key), cat(domain('boot-admission'), C(unsigned)), unhex(signature))) throw Error('signature');
for (const [key, value] of Object.entries({url: proof.url + '&changed=1', body_sha256: '00'.repeat(32), time: proof.time + 1, nonce: 'ff'.repeat(16), admission_key: '01'.repeat(32)})) {
  if (await verify(unhex(proof.admission_key), cat(domain('boot-admission'), C({...unsigned, [key]: value})), unhex(signature))) throw Error('mutation');
}
console.log('boot-admission-vector-ok');
''');
    final vector = File('${directory.path}/vector.json');
    await vector.writeAsString(
      jsonEncode({'header': header, 'url': url, 'body': base64Encode(body)}),
    );
    final result = await Process.run('bun', [script.path, vector.path]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout.toString().trim(), 'boot-admission-vector-ok');
  });
}

void failureTests() {
  test(
    'local nonce, header-limit and protected-key failures log codes only',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final keys = DeviceKeyStore(identity: const LocalDataIdentity.guest());
      final invalidNonce = BootAdmission(
        keys: keys,
        origin: Uri.parse('https://mailbox.example'),
        nonce: () => [],
      );
      await expectLater(
        invalidNonce.proof('https://mailbox.example/e2e/v1', []),
        throwsA(isA<BootAdmissionException>()),
      );
      final tooLarge = BootAdmission(
        keys: keys,
        origin: Uri.parse('https://mailbox.example'),
      );
      await expectLater(
        tooLarge.proof(
          'https://mailbox.example/e2e/v1?padding=${'a' * 5000}',
          [],
        ),
        throwsA(isA<BootAdmissionException>()),
      );
      FlutterSecureStorage.setMockInitialValues({
        'e2e_device_keys_v1': 'corrupt-private-record-canary',
      });
      await expectLater(
        tooLarge.proof('https://mailbox.example/e2e/v1', []),
        throwsA(isA<DeviceKeyStoreException>()),
      );
      expect(
        lines.where((l) => l.contains('api.boot_admission.failed')),
        hasLength(3),
      );
      expect(lines.join(), contains('errorCode=boot_proof_invalid'));
      for (final reason in ['invalid_nonce', 'invalid_header', 'key_load']) {
        expect(lines.join(), contains('reason=$reason'));
      }
      expect(lines.join(), contains('errorCode=device_key_record_invalid'));
      expect(lines.join(), isNot(contains('corrupt-private-record-canary')));
      expect(lines.join(), isNot(contains('padding')));
    },
  );
  for (final failure in BootAdmissionFailure.values) {
    test(
      'relay ${failure.code} is typed and logged without payloads',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final status = switch (failure) {
          BootAdmissionFailure.disabled => 403,
          BootAdmissionFailure.invalid => 401,
          BootAdmissionFailure.replayed => 409,
          _ => 429,
        };
        final adapter = FixtureAdapter(
          (_) => reply({
            'error': failure.code,
            'private': 'response-canary',
          }, status: status),
        );
        final admission = BootAdmission(
          keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
          origin: Uri.parse('https://mailbox.example'),
        );
        final box = ByocBootMailbox(
          () async => null,
          admission: admission,
          adapter: adapter,
        );
        addTearDown(box.retire);
        await expectLater(
          box.request(
            'wss://mailbox.example/e2e/v1',
            'gw-private-binding-canary',
            'grant',
            {'secret': 'setup-canary'},
          ),
          throwsA(
            isA<BootAdmissionException>().having(
              (e) => e.failure,
              'typed failure',
              failure,
            ),
          ),
        );
        expect(
          lines.any(
            (l) =>
                l.contains('api.boot_mailbox.failed') &&
                l.contains('errorCode=${failure.code}'),
          ),
          isTrue,
        );
        final output = lines.join();
        final proofHeader =
            adapter.requests.single.headers['X-Unbound-Boot-Proof'] as String;
        final proof = protocolMap(
          parseCanonical(base64Url.decode(base64Url.normalize(proofHeader))),
        );
        for (final secret in [
          'response-canary',
          'setup-canary',
          'private-binding-canary',
          'mailbox.example',
          proofHeader,
          proof['admission_key'] as String,
          proof['signature'] as String,
        ]) {
          expect(output, isNot(contains(secret)));
        }
      },
    );
  }
  test(
    'retry signs new nonce and account bearer bypasses Guest signer',
    () async {
      var calls = 0;
      final adapter = FixtureAdapter(
        (_) => ++calls == 1
            ? reply({'error': 'boot_proof_replayed'}, status: 409)
            : reply({'type': 'reserved'}),
      );
      final signer = BootAdmission(
        keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
        origin: Uri.parse('https://mailbox.example'),
      );
      final box = ByocBootMailbox(
        () async => null,
        admission: signer,
        adapter: adapter,
      );
      addTearDown(box.retire);
      await expectLater(
        box.request('wss://mailbox.example/e2e/v1', 'gw-retry', 'grant', {}),
        throwsA(isA<BootAdmissionException>()),
      );
      await box.request(
        'wss://mailbox.example/e2e/v1',
        'gw-retry',
        'grant',
        {},
      );
      expect(
        adapter.requests[0].headers['X-Unbound-Boot-Proof'],
        isNot(adapter.requests[1].headers['X-Unbound-Boot-Proof']),
      );
      final nonces = adapter.requests
          .map(
            (request) => protocolMap(
              parseCanonical(
                base64Url.decode(
                  base64Url.normalize(
                    request.headers['X-Unbound-Boot-Proof'] as String,
                  ),
                ),
              ),
            )['nonce'],
          )
          .toSet();
      expect(nonces, hasLength(2));
      final account = ByocBootMailbox(
        () async => 'account-canary',
        admission: BootAdmission(
          keys: signer.keys,
          origin: Uri.parse('https://wrong.example'),
          requireCurrent: () => throw StateError('must not sign'),
        ),
        adapter: adapter,
      );
      addTearDown(account.retire);
      await account.request(
        'wss://mailbox.example/e2e/v1',
        'gw-account',
        'grant',
        {},
      );
      expect(
        adapter.requests.last.headers['authorization'],
        'Bearer account-canary',
      );
      expect(
        adapter.requests.last.headers.containsKey('X-Unbound-Boot-Proof'),
        isFalse,
      );
    },
  );
  test('proof refuses other destination and logs stable error', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final signer = BootAdmission(
      keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
      origin: Uri.parse('https://mailbox.example'),
    );
    for (final url in [
      'https://other.example/e2e/v1',
      'http://mailbox.example/e2e/v1',
      'https://mailbox.example/wrong',
      'https://user@mailbox.example/e2e/v1',
      'https://mailbox.example/e2e/v1#fragment',
    ]) {
      await expectLater(
        signer.proof(url, []),
        throwsA(isA<BootAdmissionException>()),
      );
    }
    expect(
      lines.where(
        (l) =>
            l.contains('api.boot_admission.failed') &&
            l.contains('boot_proof_invalid'),
      ),
      hasLength(5),
    );
  });
  test(
    'retirement cancels an in-flight Guest request and fences late result',
    () async {
      final started = Completer<void>(), release = Completer<ResponseBody>();
      final adapter = FixtureAdapter((_) {
        started.complete();
        return release.future;
      });
      final box = ByocBootMailbox(
        () async => null,
        admission: BootAdmission(
          keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
          origin: Uri.parse('https://mailbox.example'),
        ),
        adapter: adapter,
      );
      final operation = box.request(
        'wss://mailbox.example/e2e/v1',
        'gw-cancel',
        'grant',
        {},
      );
      final assertion = expectLater(operation, throwsA(isA<ByocException>()));
      await started.future;
      box.retire();
      release.complete(reply({'type': 'grant'}));
      await assertion;
      expect(adapter.requests.single.cancelToken!.isCancelled, isTrue);
    },
  );
}
