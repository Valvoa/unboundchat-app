// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/installer_authenticity_verifier.dart';
import 'package:unboundchat/services/update/update_info.dart';

import '../../../helpers/fake_play_updates.dart';

final class _CountingResponseAdapter implements HttpClientAdapter {
  _CountingResponseAdapter(
    this.body, {
    this.statusCode = 200,
    this.redirectUri,
    this.failureType,
  });

  final String body;
  final int statusCode;
  final Uri? redirectUri;
  final DioExceptionType? failureType;
  int requestCount = 0;
  RequestOptions? requestOptions;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestCount++;
    requestOptions = options;
    if (failureType case final type?) {
      throw DioException(requestOptions: options, type: type);
    }
    return ResponseBody.fromString(
        body,
        statusCode,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      )
      ..redirects = redirectUri == null
          ? []
          : [RedirectRecord(302, 'GET', redirectUri!)];
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> logLines;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.unboundchat.test',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    logLines = <String>[];
    AppLogger.instance
      ..updateSettings(
        const LogSettings(debugEnabled: true, analyticsEnabled: true),
      )
      ..installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance
      ..clearSessionSink()
      ..updateSettings(const LogSettings());
  });

  group('manifest response classification', () {
    for (final (status, code) in [
      (429, AppErrorCode.providerRateLimited),
      (500, AppErrorCode.providerServiceUnavailable),
      (502, AppErrorCode.providerServiceUnavailable),
      (503, AppErrorCode.providerServiceUnavailable),
      (504, AppErrorCode.providerServiceUnavailable),
      (599, AppErrorCode.providerServiceUnavailable),
      (400, AppErrorCode.providerInvalidRequest),
      (403, AppErrorCode.providerInvalidRequest),
      (404, AppErrorCode.providerInvalidRequest),
      (422, AppErrorCode.providerInvalidRequest),
      (201, AppErrorCode.providerApiError),
      (204, AppErrorCode.providerApiError),
    ]) {
      test('HTTP $status returns and logs $code', () async {
        final adapter = _CountingResponseAdapter(
          'not a manifest',
          statusCode: status,
        );
        final service = AppUpdateService(
          dio: Dio()..httpClientAdapter = adapter,
          isWindows: () => false,
          isAndroid: () => true,
          isDirectAndroid: () => false,
        );

        final result = await service.checkForUpdates(force: true);

        expect(result.error, code);
        expect(result.updateAvailable, isFalse);
        expect(result.currentVersion, '1.0.0');
        expect(result.currentBuildNumber, 1);
        expect(adapter.requestCount, 1);
        expect(adapter.requestOptions!.followRedirects, isFalse);
        expect(
          logLines,
          contains(
            allOf(
              contains('event=ui.update_check.failed'),
              contains('errorCode=$code'),
              contains('errorType='),
            ),
          ),
        );
      });
    }

    for (final status in [300, 301, 302, 303, 304, 307, 308]) {
      test('HTTP $status stays an origin failure', () async {
        final adapter = _CountingResponseAdapter('', statusCode: status);
        final service = AppUpdateService(
          dio: Dio()..httpClientAdapter = adapter,
          isWindows: () => false,
          isAndroid: () => true,
          isDirectAndroid: () => false,
        );

        final result = await service.checkForUpdates(force: true);

        expect(result.error, AppErrorCode.updateManifestOriginInvalid);
        expect(adapter.requestCount, 1);
        expect(
          logLines,
          contains(
            allOf(
              contains('event=ui.update_check.failed'),
              contains('errorCode=update_manifest_origin_invalid'),
            ),
          ),
        );
      });
    }

    for (final status in [200, 429, 503]) {
      test('a different realUri takes precedence over HTTP $status', () async {
        final adapter = _CountingResponseAdapter(
          '{}',
          statusCode: status,
          redirectUri: Uri.parse('https://untrusted.invalid/latest.json'),
        );
        final service = AppUpdateService(
          dio: Dio()..httpClientAdapter = adapter,
          isWindows: () => false,
          isAndroid: () => true,
          isDirectAndroid: () => false,
        );

        final result = await service.checkForUpdates(force: true);

        expect(result.error, AppErrorCode.updateManifestOriginInvalid);
        expect(
          logLines,
          contains(
            allOf(
              contains('event=ui.update_check.failed'),
              contains('errorCode=update_manifest_origin_invalid'),
            ),
          ),
        );
      });
    }

    for (final type in [
      DioExceptionType.connectionError,
      DioExceptionType.connectionTimeout,
      DioExceptionType.receiveTimeout,
    ]) {
      test('network $type keeps its existing outcome', () async {
        final adapter = _CountingResponseAdapter('', failureType: type);
        final service = AppUpdateService(
          dio: Dio()..httpClientAdapter = adapter,
          isWindows: () => false,
          isAndroid: () => true,
          isDirectAndroid: () => false,
        );
        final timedOut = type != DioExceptionType.connectionError;

        final result = await service.checkForUpdates(force: true);

        expect(result.error, contains('DioException'));
        expect(result.error, isNot(contains('update_manifest_origin_invalid')));
        expect(result.updateAvailable, isFalse);
        expect(
          logLines,
          contains(
            allOf(
              contains(
                timedOut
                    ? 'event=settings.update_check.degraded'
                    : 'event=ui.update_check.failed',
              ),
              contains('timedOut=$timedOut'),
              contains('errorType=DioException'),
            ),
          ),
        );
      });
    }
  });

  test(
    'Windows without a verifier returns no update before any HTTP request',
    () async {
      final adapter = _CountingResponseAdapter('{}');
      final dio = Dio()..httpClientAdapter = adapter;
      final service = AppUpdateService(
        dio: dio,
        isWindows: () => true,
        isAndroid: () => false,
      );

      final result = await service.checkForUpdates(force: true);

      expect(result.updateAvailable, isFalse);
      expect(result.error, isNull);
      expect(result.currentVersion, '1.0.0');
      expect(result.currentBuildNumber, 1);
      expect(adapter.requestCount, 0);
      expect(
        logLines,
        contains(
          allOf(
            contains('event=ui.update_check.trace'),
            contains('reason=manifest_verifier_absent'),
            contains(' DEBUG   [UI] '),
          ),
        ),
      );
    },
  );

  test('Windows without a verifier emits no failed event', () async {
    final adapter = _CountingResponseAdapter('{}');
    final dio = Dio()..httpClientAdapter = adapter;
    final service = AppUpdateService(
      dio: dio,
      isWindows: () => true,
      isAndroid: () => false,
    );

    await service.checkForUpdates(force: true);

    expect(logLines, isNot(contains(contains('event=ui.update_check.failed'))));
  });

  test(
    'Windows with a verifier keeps manifest verification failures at ERROR',
    () async {
      final adapter = _CountingResponseAdapter(
        jsonEncode({'signature_algorithm': 'Ed25519'}),
      );
      final dio = Dio()..httpClientAdapter = adapter;
      final verifier = UpdateManifestVerifier.fromBase64Url(
        base64UrlEncode(Uint8List(32)).replaceAll('=', ''),
      );
      final service = AppUpdateService(
        dio: dio,
        manifestVerifier: verifier,
        isWindows: () => true,
        isAndroid: () => false,
      );

      final result = await service.checkForUpdates(force: true);

      expect(result.updateAvailable, isFalse);
      expect(result.error, 'update_manifest_signature_missing');
      expect(adapter.requestCount, 1);
      expect(
        logLines,
        contains(
          allOf(
            contains('event=ui.update_check.failed'),
            contains('manifestCode=update_manifest_signature_missing'),
            contains(' ERROR   [UI] '),
          ),
        ),
      );
    },
  );

  test('non-Windows keeps the legacy Android manifest path', () async {
    final adapter = _CountingResponseAdapter(
      jsonEncode({
        'version': '1.0.0',
        'build_number': 1,
        'download_url': 'https://unboundchat.net/download',
        'android_version': '1.0.0',
        'android_build_number': 1,
      }),
    );
    final dio = Dio()..httpClientAdapter = adapter;
    final service = AppUpdateService(
      dio: dio,
      isWindows: () => false,
      isAndroid: () => true,
    );

    final result = await service.checkForUpdates(force: true);

    expect(result.updateAvailable, isFalse);
    expect(result.error, isNull);
    expect(adapter.requestCount, 1);
    expect(
      logLines,
      isNot(contains(contains('reason=manifest_verifier_absent'))),
    );
    expect(logLines, isNot(contains(contains('event=ui.update_check.failed'))));
  });

  test('manifest uses the Android build instead of the common build', () async {
    final adapter = _CountingResponseAdapter(
      jsonEncode({
        'version': '1.1.0',
        'build_number': 99,
        'download_url': 'https://unboundchat.net/download',
        'android_version': '1.1.0',
        'android_build_number': 4,
      }),
    );
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = adapter,
      isWindows: () => false,
      isAndroid: () => true,
      isDirectAndroid: () => false,
    );
    final result = await service.checkForUpdates(force: true);
    expect(result.latestBuildCode, 4);
    expect(result.behindCount, 3);
    expect(
      logLines,
      contains(allOf(contains('result=available'), contains('behindCount=3'))),
    );
  });

  test(
    'direct Windows accepts the signed release and offers website download',
    () async {
      final fixture = await _signedDirectManifest();
      final adapter = _CountingResponseAdapter(jsonEncode(fixture.$1));
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = adapter,
        manifestVerifier: fixture.$2,
        isWindows: () => true,
        isAndroid: () => false,
        isStoreWindows: () => false,
      );

      final result = await service.checkForUpdates(force: true);

      expect(result.updateAvailable, isTrue);
      expect(result.updateInfo!.version, '1.5.141');
      expect(result.latestBuildCode, 526);
      expect(result.behindCount, 525);
      expect(result.updateInfo!.canInstallWindowsUpdate, isFalse);
      expect(adapter.requestCount, 1);
    },
  );

  for (final windows in [true, false]) {
    for (final mandatory in [true, false]) {
      test(
        'direct skipped update mandatory=$mandatory windows=$windows',
        () async {
          SharedPreferences.setMockInitialValues({
            'skipped_update_version': '1.5.141',
          });
          final fixture = await _signedDirectManifest(mandatory: mandatory);
          final service = AppUpdateService(
            dio: Dio()
              ..httpClientAdapter = _CountingResponseAdapter(
                jsonEncode(fixture.$1),
              ),
            manifestVerifier: fixture.$2,
            isWindows: () => windows,
            isAndroid: () => !windows,
            isDirectAndroid: () => !windows,
            isStoreWindows: () => false,
          );
          final result = await service.checkForUpdates();
          expect(result.updateAvailable, mandatory);
          expect(result.isForced, mandatory);
        },
      );
    }
  }

  test('direct Android requires a signed APK identity', () async {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.marko.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: 'com.android.vending',
    );
    final play = FakePlayUpdates();
    final fixture = await _signedDirectManifest();
    final adapter = _CountingResponseAdapter(jsonEncode(fixture.$1));
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = adapter,
      manifestVerifier: fixture.$2,
      isWindows: () => false,
      isAndroid: () => true,
      isDirectAndroid: () => true,
      playUpdates: play,
    );

    final result = await service.checkForUpdates(force: true);

    expect(play.checks, 0);
    expect(result.playAction, isNull);
    expect(service.isDirectAndroidBuild, isTrue);
    expect(result.latestBuildCode, 526);
    expect(result.behindCount, 525);
    expect(result.updateAvailable, isTrue);
    expect(result.updateInfo!.hasVerifiedAndroidArtifact, isTrue);
    expect(adapter.requestCount, 1);
  });

  for (final windows in [true, false]) {
    test(
      'Android-only signed release keeps Windows retired: $windows',
      () async {
        final fixture = await _signedDirectManifest(retiredWindows: true);
        final adapter = _CountingResponseAdapter(jsonEncode(fixture.$1));
        final service = AppUpdateService(
          dio: Dio()..httpClientAdapter = adapter,
          manifestVerifier: fixture.$2,
          isWindows: () => windows,
          isAndroid: () => !windows,
          isStoreWindows: () => false,
          isDirectAndroid: () => !windows,
        );
        final result = await service.checkForUpdates(force: true);
        expect(result.updateAvailable, !windows);
        expect(result.error, isNull);
        expect(adapter.requestCount, 1);
        if (!windows) {
          expect(result.updateInfo!.hasVerifiedAndroidArtifact, isTrue);
          expect(result.updateInfo!.hasVerifiedWindowsArtifact, isFalse);
        }
      },
    );
  }

  test('Store Windows keeps its prompt but cannot install directly', () async {
    final fixture = await _signedDirectManifest(
      publisher: 'CN=UnboundChat Test Publisher',
    );
    final adapter = _CountingResponseAdapter(jsonEncode(fixture.$1));
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = adapter,
      manifestVerifier: fixture.$2,
      isWindows: () => true,
      isAndroid: () => false,
      isStoreWindows: () => true,
      temporaryDirectory: () async =>
          throw StateError('unexpected_temp_directory'),
    );

    final result = await service.checkForUpdates(force: true);

    expect(result.updateAvailable, isTrue);
    expect(adapter.requestCount, 1);
    await expectLater(
      service.downloadUpdate(result.updateInfo!),
      throwsA(
        isA<UpdateInstallerVerificationException>().having(
          (error) => error.code,
          'code',
          'installer_updates_disabled',
        ),
      ),
    );
  });

  test('direct download action opens the website instead of an APK', () async {
    Uri? opened;
    final service = AppUpdateService(
      isWindows: () => false,
      isAndroid: () => true,
      isDirectAndroid: () => true,
      directDownloadLauncher: (uri) async {
        opened = uri;
        return true;
      },
    );

    await service.openDirectDownloadPage();

    expect(opened, Uri.parse('https://unboundchat.net/#download'));
  });

  for (final (platform, android, windows) in [
    ('direct APK', true, false),
    ('Windows Store', false, true),
    ('Linux', false, false),
  ]) {
    test('$platform keeps its existing unforced entry eligibility', () async {
      SharedPreferences.setMockInitialValues({
        'last_update_check': DateTime.now().millisecondsSinceEpoch,
      });
      PackageInfo.setMockInitialValues(
        appName: 'UnboundChat',
        packageName: 'com.unboundchat.test',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
        installerStore: 'com.android.vending',
      );
      final (payload, verifier) = await _signedDirectManifest();
      final adapter = _CountingResponseAdapter(jsonEncode(payload));
      final play = FakePlayUpdates();
      final service = AppUpdateService(
        dio: Dio()..httpClientAdapter = adapter,
        manifestVerifier: verifier,
        isWindows: () => windows,
        isAndroid: () => android,
        isStoreWindows: () => windows,
        isDirectAndroid: () => android,
        playUpdates: play,
      );

      for (final playEntry in [false, true]) {
        logLines.clear();
        // A direct APK start-up or return check passes the one-hour limit.
        final admitted = android && playEntry;
        final result = await service.checkForUpdates(playEntry: playEntry);
        expect(result.error, isNull);
        expect(result.updateAvailable, admitted);
        expect(adapter.requestCount, admitted ? 1 : 0);
        expect(play.checks, 0);
        expect(
          logLines.where((line) => line.contains('reason=rate_limited')),
          hasLength((android || windows) && !admitted ? 1 : 0),
        );
      }
    });
  }
}

Future<(Map<String, dynamic>, UpdateManifestVerifier)> _signedDirectManifest({
  String? publisher,
  bool retiredWindows = false,
  bool mandatory = false,
}) async {
  final payload = <String, dynamic>{
    'manifest_version': 2,
    'windows_update_enabled': true,
    'version': '1.5.141',
    'build_number': 526,
    'download_url':
        'https://releases.unboundchat.net/v1.5.141/windows/'
        'UnboundChat-1.5.141+526-direct-Setup.exe',
    'release_notes': null,
    'release_date': '2026-09-26T00:00:00Z',
    'min_version': mandatory ? '1.1.0' : null,
    'file_size': 10,
    'installer_sha256': 'a' * 64,
    'authenticode_publisher': publisher,
    'android_version': '1.5.141',
    'android_build_number': 526,
    'android_min_version': mandatory ? '1.1.0' : null,
    'android_download_url':
        'https://releases.unboundchat.net/v1.5.141/android/'
        'UnboundChat-1.5.141+526-direct.apk',
    'android_file_size': 11,
    'android_sha256': 'b' * 64,
  };
  if (retiredWindows) {
    payload['windows_update_enabled'] = false;
    for (final key in [
      'download_url',
      'file_size',
      'installer_sha256',
      'authenticode_publisher',
    ]) {
      payload.remove(key);
    }
  }
  final algorithm = Ed25519();
  final keyPair = await algorithm.newKeyPairFromSeed(
    List<int>.generate(32, (i) => i),
  );
  try {
    final publicKey = await keyPair.extractPublicKey();
    final bytes = utf8.encode(jsonEncode(payload));
    final signature = await algorithm.sign(bytes, keyPair: keyPair);
    String encode(List<int> value) =>
        base64Url.encode(value).replaceAll('=', '');
    return (
      {
        ...payload,
        'signature_algorithm': 'Ed25519',
        'signed_payload': encode(bytes),
        'signature': encode(signature.bytes),
      },
      UpdateManifestVerifier.fromBase64Url(encode(publicKey.bytes)),
    );
  } finally {
    keyPair.destroy();
  }
}
