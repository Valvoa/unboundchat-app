// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(
    'com.aboutyou.dart_packages.sign_in_with_apple',
  );
  final port = platformAppleSignIn;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'store adapter preserves scopes, nonce and returned identity token',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'performAuthorizationRequest');
        expect(call.arguments, [
          {
            'type': 'appleid',
            'nonce': 'hashed-nonce',
            'scopes': ['email', 'fullName'],
          },
        ]);
        return {
          'type': 'appleid',
          'authorizationCode': 'synthetic-code',
          'identityToken': 'synthetic-token',
        };
      });
      expect(
        await port.identityToken(nonce: 'hashed-nonce'),
        'synthetic-token',
      );
    },
  );

  for (final code in AppleAuthErrorCode.values) {
    test(
      'store adapter maps native ${code.name} without losing UI message',
      () async {
        messenger.setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(
            code: 'authorization-error/${code.name}',
            message: 'PRIVATE_LOCAL_MESSAGE',
          );
        });
        await expectLater(
          port.identityToken(nonce: 'nonce'),
          throwsA(
            isA<AppleAuthException>()
                .having((error) => error.code, 'code', code)
                .having(
                  (error) => error.message,
                  'message',
                  'PRIVATE_LOCAL_MESSAGE',
                )
                .having(
                  (error) => error.toString(),
                  'safe description',
                  isNot(contains('PRIVATE_LOCAL_MESSAGE')),
                ),
          ),
        );
      },
    );
  }
}
