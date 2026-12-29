// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/installer_authenticity_verifier.dart';
import 'package:unboundchat/services/update/update_info.dart';

void main() {
  late Directory temporaryDirectory;
  late File installerFile;
  late UpdateInfo updateInfo;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'unboundchat-installer-test-',
    );
    installerFile = File(
      '${temporaryDirectory.path}${Platform.pathSeparator}installer.exe',
    );
    await installerFile.writeAsBytes(const [1, 2, 3, 4]);
    updateInfo = await _signedUpdateInfo(
      size: 4,
      digest: sha256.convert(const [1, 2, 3, 4]).toString(),
    );
  });

  tearDown(() async {
    if (await temporaryDirectory.exists()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  for (final slow in [false, true]) {
    test(
      'download cancels ${slow ? 'continuous slow delivery' : 'streaming overrun'} and removes partial files',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var cancelled = false;
        var chunks = 0;
        final progress = <int>[];
        if (slow) {
          updateInfo = await _signedUpdateInfo(size: 1000, digest: 'a' * 64);
        }
        final adapter = _StreamAdapter(() async* {
          while (chunks < 100) {
            await Future<void>.delayed(Duration(milliseconds: slow ? 20 : 1));
            chunks++;
            yield Uint8List.fromList(slow ? [1] : List.filled(32, 1));
          }
        }(), () => cancelled = true);
        final service = AppUpdateService(
          dio: Dio()..httpClientAdapter = adapter,
          isWindows: () => true,
          isStoreWindows: () => false,
          temporaryDirectory: () async => temporaryDirectory,
          installerVerifier: _RecordingVerifier([]),
          downloadDeadline: Duration(milliseconds: slow ? 200 : 2000),
        );
        await expectLater(
          service.downloadUpdate(
            updateInfo,
            onProgress: (received, _) => progress.add(received),
          ),
          slow
              ? throwsA(isA<TimeoutException>())
              : _throwsInstallerCode('installer_size_mismatch'),
        );
        expect(chunks, lessThan(100));
        if (!slow) expect(progress, isEmpty);
        expect(cancelled, isTrue);
        expect(
          await temporaryDirectory.list().where((f) => f is Directory).toList(),
          isEmpty,
        );
        expect(
          logs,
          contains(
            contains(
              slow
                  ? 'event=performance.bounded_operation.timed_out'
                  : 'event=ui.update_download.failed',
            ),
          ),
        );
      },
    );
  }

  test('bounded download preserves final artifact verification', () async {
    final adapter = _StreamAdapter(
      Stream.value(Uint8List.fromList([1, 2, 3, 4])),
      () {},
    );
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = adapter,
      isWindows: () => true,
      isStoreWindows: () => false,
      temporaryDirectory: () async => temporaryDirectory,
      installerVerifier: WindowsInstallerAuthenticityVerifier(
        identityReader: (_) async => const AuthenticodeIdentity(
          isValid: true,
          publisher: 'CN=UnboundChat Test Publisher',
        ),
      ),
    );
    final installer = await service.downloadUpdate(updateInfo);
    expect(await File(installer.path).readAsBytes(), [1, 2, 3, 4]);
  });

  test('accepts matching SHA-256 and Authenticode publisher', () async {
    final verifier = WindowsInstallerAuthenticityVerifier(
      identityReader: (_) async => const AuthenticodeIdentity(
        isValid: true,
        publisher: 'CN=UnboundChat Test Publisher',
      ),
    );

    await verifier.verify(
      VerifiedUpdateInstaller(path: installerFile.path, updateInfo: updateInfo),
    );
  });

  test('rejects an artifact when the signed kill switch is off', () async {
    final disabledUpdate = await _signedUpdateInfo(
      size: 4,
      digest: sha256.convert(const [1, 2, 3, 4]).toString(),
      windowsUpdateEnabled: false,
    );
    final verifier = WindowsInstallerAuthenticityVerifier(
      identityReader: (_) async => const AuthenticodeIdentity(
        isValid: true,
        publisher: 'CN=UnboundChat Test Publisher',
      ),
    );

    await expectLater(
      verifier.verify(
        VerifiedUpdateInstaller(
          path: installerFile.path,
          updateInfo: disabledUpdate,
        ),
      ),
      _throwsInstallerCode('installer_updates_disabled'),
    );
  });

  test('rejects hash tampering before reading Authenticode identity', () async {
    var identityReads = 0;
    final verifier = WindowsInstallerAuthenticityVerifier(
      identityReader: (_) async {
        identityReads++;
        return const AuthenticodeIdentity(
          isValid: true,
          publisher: 'CN=UnboundChat Test Publisher',
        );
      },
    );
    await installerFile.writeAsBytes(const [4, 3, 2, 1]);

    await expectLater(
      verifier.verify(
        VerifiedUpdateInstaller(
          path: installerFile.path,
          updateInfo: updateInfo,
        ),
      ),
      _throwsInstallerCode('installer_sha256_mismatch'),
    );
    expect(identityReads, 0);
  });

  test('rejects a valid signature from the wrong publisher', () async {
    final verifier = WindowsInstallerAuthenticityVerifier(
      identityReader: (_) async => const AuthenticodeIdentity(
        isValid: true,
        publisher: 'CN=Attacker Publisher',
      ),
    );

    await expectLater(
      verifier.verify(
        VerifiedUpdateInstaller(
          path: installerFile.path,
          updateInfo: updateInfo,
        ),
      ),
      _throwsInstallerCode('installer_publisher_mismatch'),
    );
  });

  test('re-verifies immediately before starting the installer', () async {
    final events = <String>[];
    final verifier = _RecordingVerifier(events);
    final service = AppUpdateService(
      installerVerifier: verifier,
      processLauncher: (_, _) async => events.add('launch'),
      delay: (_) async => events.add('delay'),
      exitApp: () async => events.add('exit'),
    );

    await service.launchInstaller(
      VerifiedUpdateInstaller(path: installerFile.path, updateInfo: updateInfo),
    );

    expect(events, ['verify', 'launch', 'delay', 'exit']);
  });

  test('never starts an installer when final verification fails', () async {
    var launched = false;
    final service = AppUpdateService(
      installerVerifier: _RejectingVerifier(),
      processLauncher: (_, _) async => launched = true,
      delay: (_) async {},
      exitApp: () async {},
    );

    await expectLater(
      service.launchInstaller(
        VerifiedUpdateInstaller(
          path: installerFile.path,
          updateInfo: updateInfo,
        ),
      ),
      _throwsInstallerCode('installer_sha256_mismatch'),
    );
    expect(launched, isFalse);
  });
}

Matcher _throwsInstallerCode(String code) => throwsA(
  isA<UpdateInstallerVerificationException>().having(
    (error) => error.code,
    'code',
    code,
  ),
);

Future<UpdateInfo> _signedUpdateInfo({
  required int size,
  required String digest,
  bool windowsUpdateEnabled = true,
}) async {
  final payload = <String, dynamic>{
    'manifest_version': 2,
    'windows_update_enabled': windowsUpdateEnabled,
    'version': '1.6.0',
    'build_number': 500,
    'download_url':
        'https://releases.unboundchat.net/v1.6.0/UnboundChat-Setup.exe',
    'release_notes': 'Security update',
    'release_date': '2026-07-19T12:00:00Z',
    'min_version': null,
    'file_size': size,
    'installer_sha256': digest,
    'authenticode_publisher': 'CN=UnboundChat Test Publisher',
    'android_version': '1.6.0',
    'android_build_number': 500,
    'android_min_version': null,
  };
  final payloadBytes = utf8.encode(jsonEncode(payload));
  final algorithm = Ed25519();
  final keyPair = await algorithm.newKeyPairFromSeed(
    List<int>.generate(32, (index) => index),
  );
  try {
    final publicKey = await keyPair.extractPublicKey();
    final signature = await algorithm.sign(payloadBytes, keyPair: keyPair);
    final verifier = UpdateManifestVerifier.fromBase64Url(
      _encode(publicKey.bytes),
    );
    return verifier.verifyAndParse({
      ...payload,
      'signature_algorithm': 'Ed25519',
      'signed_payload': _encode(payloadBytes),
      'signature': _encode(signature.bytes),
    });
  } finally {
    keyPair.destroy();
  }
}

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

class _RecordingVerifier implements InstallerAuthenticityVerifier {
  _RecordingVerifier(this.events);

  final List<String> events;

  @override
  Future<void> verify(VerifiedUpdateInstaller installer) async {
    events.add('verify');
  }
}

class _RejectingVerifier implements InstallerAuthenticityVerifier {
  @override
  Future<void> verify(VerifiedUpdateInstaller installer) {
    throw const UpdateInstallerVerificationException(
      'installer_sha256_mismatch',
    );
  }
}

class _StreamAdapter implements HttpClientAdapter {
  _StreamAdapter(this.stream, this.onCancel);
  final Stream<Uint8List> stream;
  final void Function() onCancel;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    unawaited(cancelFuture?.then((_) => onCancel()));
    return ResponseBody(stream, 200);
  }

  @override
  void close({bool force = false}) {}
}
