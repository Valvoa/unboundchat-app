// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/big_code.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/chatgpt_subscription_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/screens/chatgpt_subscription_screen.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/test_app.dart';

class _MemoryStorage extends SecureStorageService {
  _MemoryStorage(this.credentials);

  final String? credentials;

  @override
  Future<String?> readCodexCredentials() async => credentials;
}

class _Controller extends Mock implements ChatGptSubscriptionController {}

void main() {
  testWidgets(
    'failed polling clears waiting challenge and allows immediate retry',
    (tester) async {
      const launcher = MethodChannel('plugins.flutter.io/url_launcher');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        launcher,
        (_) async => true,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          launcher,
          null,
        ),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final controller = _Controller();
      final polling = Completer<void>();
      when(() => controller.isConnected()).thenAnswer((_) async => false);
      when(() => controller.beginLogin()).thenAnswer(
        (_) async => ChatGptLoginChallenge(
          userCode: 'TEST-CODE',
          verificationUri: Uri.parse('https://example.test/device'),
        ),
      );
      when(() => controller.finishLogin()).thenAnswer((_) => polling.future);
      await tester.pumpWidget(
        createTestApp(
          child: const ChatGptSubscriptionScreen(),
          overrides: [
            chatGptSubscriptionControllerProvider.overrideWithValue(controller),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CtaButton, 'Sign In'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(BigCode), findsOneWidget);
      polling.completeError(StateError('polling expired'));
      await tester.pumpAndSettle();
      expect(find.byType(BigCode), findsNothing);
      expect(find.widgetWithText(CtaButton, 'Sign In'), findsOneWidget);
      expect(
        logs.any((line) => line.contains('auth.chatgpt_operation.failed')),
        isTrue,
      );
      final nextPolling = Completer<void>();
      when(
        () => controller.finishLogin(),
      ).thenAnswer((_) => nextPolling.future);
      await tester.tap(find.widgetWithText(CtaButton, 'Sign In'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(BigCode), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      nextPolling.complete();
      await tester.pumpAndSettle();
      verify(() => controller.cancelLogin()).called(1);
      expect(find.widgetWithText(CtaButton, 'Sign In'), findsOneWidget);
    },
  );

  for (final (name, theme, size) in [
    ('light phone', AppTheme.light, const Size(390, 844)),
    ('dark desktop', AppTheme.dark, const Size(1024, 768)),
  ]) {
    testWidgets('$name shows a usable sign-in action', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        createTestApp(
          child: const ChatGptSubscriptionScreen(),
          overrides: [
            codexAuthProvider.overrideWithValue(
              CodexAuthService(storage: _MemoryStorage(null)),
            ),
          ],
          theme: theme,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('ChatGPT account'), findsWidgets);
      expect(find.widgetWithText(CtaButton, 'Sign In'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
