// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/backup/backup_models.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_google_sign_in_port.dart';
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

void main() {
  late FakeGoogleSignInPort port;
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    SharedPreferences.setMockInitialValues({});
    port = FakeGoogleSignInPort();
  });
  tearDown(() async {
    BackendBuildProfile.debugSelectedOverride = null;
    await port.events.close();
  });

  test(
    'Drive uses the fake port in the same order and revokes on sign-out',
    () async {
      final drive = GoogleDriveProvider(googleSignInPort: port);
      expect((await drive.signIn()).success, isTrue);
      expect(port.calls, [
        'initialize',
        'supportsAuthenticate',
        'authenticate',
        'headers',
      ]);
      expect(port.hints.single, ['https://www.googleapis.com/auth/drive.file']);
      expect(port.headerRequests.single.prompt, isFalse);
      expect(await drive.isAuthenticated(), isTrue);
      expect((await drive.getUserInfo())?.email, 'a@example.test');
      await drive.signOut();
      expect(port.calls.last, 'disconnect');
      expect(await drive.isAuthenticated(), isFalse);
    },
  );

  test(
    'Drive prompts for scopes only after the silent port lookup misses',
    () async {
      port.headerQueue.addAll([null, port.headers]);
      final drive = GoogleDriveProvider(googleSignInPort: port);
      expect((await drive.signIn()).success, isTrue);
      expect(port.headerRequests.map((request) => request.prompt), [
        false,
        true,
      ]);
    },
  );

  test(
    'Drive 401 refresh uses the fake authorization port without a prompt',
    () async {
      final transport = _RejectOnce();
      final client = GoogleDriveRefreshingAuthClient(
        const {'Authorization': 'Bearer expired'},
        port.authorizationClient,
        const ['https://www.googleapis.com/auth/drive.file'],
        1,
        client: transport,
      );
      addTearDown(client.close);
      final response = await client.send(
        http.Request('GET', Uri.https('example.invalid', '/')),
      );
      expect(response.statusCode, 200);
      expect(port.calls, ['headers']);
      expect(port.headerRequests.single.prompt, isFalse);
      expect(transport.headers, ['Bearer expired', 'Bearer synthetic']);
    },
  );

  test('cancel from the port stays a cancellation', () async {
    final gate = Completer<GoogleAccount>();
    port.authenticateReply = gate.future;
    final pending = GoogleDriveProvider(googleSignInPort: port).signIn();
    await Future<void>.delayed(Duration.zero);
    gate.completeError(
      const GoogleAuthException(code: GoogleAuthErrorCode.canceled),
    );
    final result = await pending;
    expect(result.success, isFalse);
    expect(result.cancelled, isTrue);
  });

  test(
    'account switch during native prompt cannot bind a Drive grant',
    () async {
      var active = const LocalDataIdentity.guest();
      final gate = Completer<GoogleAccount>();
      port.authenticateReply = gate.future;
      final drive = GoogleDriveProvider(
        googleSignInPort: port,
        activeIdentity: () => active,
      );
      final pending = drive.signIn();
      while (!port.calls.contains('authenticate')) {
        await Future<void>.delayed(Duration.zero);
      }
      active = LocalDataIdentity.authenticated('other-local-account');
      gate.complete(port.account);
      expect((await pending).success, isFalse);
      expect(port.headerRequests, isEmpty);
      expect(await drive.isAuthenticated(), isFalse);
    },
  );

  test('FOSS never claims that a prior Play grant was revoked', () async {
    final playDrive = GoogleDriveProvider(googleSignInPort: port);
    expect((await playDrive.signIn()).success, isTrue);
    final fossDrive = GoogleDriveProvider(
      googleSignInPort: foss.platformGoogleAuth.native,
    );
    await expectLater(
      fossDrive.signOut(),
      throwsA(
        isA<BackupException>().having(
          (e) => e.type,
          'type',
          BackupErrorType.cloudAuthOutcomeUnknown,
        ),
      ),
    );
    expect(await playDrive.isAuthenticated(), isFalse);
    expect(await fossDrive.getCachedUserInfo(), isNull);
    expect(port.calls.contains('disconnect'), isFalse);
  });

  test('FOSS Drive remains off and ignores a cached account', () async {
    SharedPreferences.setMockInitialValues({
      'google_drive_backup_user_v1': '{"email":"a@example.test"}',
    });
    final drive = GoogleDriveProvider(
      googleSignInPort: foss.platformGoogleAuth.native,
    );
    expect(await drive.getCachedUserInfo(), isNull);
    expect(await drive.isAuthenticated(), isFalse);
    expect((await drive.signIn()).success, isFalse);
    expect(
      (await drive.ensureAuthenticated(allowUserInteraction: true)).success,
      isFalse,
    );
  });
}

class _RejectOnce extends http.BaseClient {
  final headers = <String?>[];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    headers.add(request.headers['Authorization']);
    await request.finalize().drain<void>();
    return http.StreamedResponse(
      const Stream.empty(),
      headers.length == 1 ? 401 : 200,
    );
  }
}
