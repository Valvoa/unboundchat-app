// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _Preferences {
  Completer<SharedPreferences>? read;
  Completer<bool>? write;
  bool reject = false;
  int writes = 0;

  Future<SharedPreferences> load() =>
      read?.future ?? SharedPreferences.getInstance();

  Future<bool> save(SharedPreferences prefs) async {
    writes++;
    if (reject) return false;
    if (write != null && !await write!.future) return false;
    return prefs.setBool('onboarding_completed', true);
  }
}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Partition extends LocalDataPartitionController {
  @override
  LocalDataPartitionState build() =>
      LocalDataPartitionState.ready(const LocalDataIdentity.guest());
}

void main() {
  setUp(
    () => PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.198',
      buildNumber: '583',
      buildSignature: '',
    ),
  );
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  setUp(() => SharedPreferences.setMockInitialValues({'app_locale': 'en'}));

  for (final stuck in [false, true]) {
    testWidgets(
      'finish write ${stuck ? 'timeout' : 'refusal'} keeps onboarding actionable',
      (tester) async {
        final overrides = createTestOverrides(
          onboardingCompleted: false,
        ).overrides;
        final prefs = _Preferences()..reject = !stuck;
        if (stuck) prefs.write = Completer<bool>();
        var completions = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              onboardingPreferencesLoaderProvider.overrideWithValue(prefs.load),
              onboardingCompletionWriterProvider.overrideWithValue(prefs.save),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: OnboardingScreen(
                  initialPage: 1,
                  onComplete: () => completions++,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(
          errorLogs,
          contains(
            allOf(
              contains(
                stuck
                    ? 'event=ui.onboarding_finish.timed_out'
                    : 'event=performance.bounded_operation.failed',
              ),
              contains(
                stuck ? 'errorType=TimeoutException' : 'errorType=StateError',
              ),
              contains('errorCode=onboarding_completion_unconfirmed'),
            ),
          ),
        );
        expect(
          completions,
          0,
          reason: 'a failed or unknown write cannot open home',
        );
        expect(find.text('Skip'), findsOneWidget);
        expect(prefs.writes, 1);

        prefs.reject = false;
        await tester.tap(find.text('Skip'));
        await tester.pump();
        if (stuck) {
          expect(prefs.writes, 1, reason: 'Retry joins the first write');
          prefs.write!.complete(true);
        }
        await tester.pumpAndSettle();
        expect(completions, 1);
        final saved = await SharedPreferences.getInstance();
        await saved.reload();
        expect(saved.getBool('onboarding_completed'), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'an unread onboarding flag shows Retry, then reopens onboarding',
    (tester) async {
      final prefs = _Preferences()..read = Completer<SharedPreferences>();
      final lifecycle = _Lifecycle();
      when(lifecycle.initialize).thenReturn(null);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, state) =>
                HomeShellGate(location: state.uri, child: const Text('home')),
          ),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            onboardingPreferencesLoaderProvider.overrideWithValue(prefs.load),
            appLifecycleServiceProvider.overrideWithValue(lifecycle),
            hermesAndroidFcmBridgeProvider.overrideWithValue(null),
            hermesIosApnsBridgeProvider.overrideWithValue(null),
            localDataPartitionControllerProvider.overrideWith(_Partition.new),
          ],
          child: MaterialApp.router(
            routerConfig: router,
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('home'), findsNothing);
      expect(
        errorLogs,
        contains(
          allOf(
            contains('event=ui.onboarding_status.timed_out'),
            contains('errorType=TimeoutException'),
            contains('errorCode=onboarding_read_timed_out'),
          ),
        ),
      );
      expect(
        errorLogs.where(
          (line) => line.contains('event=ui.onboarding_status.failed'),
        ),
        isEmpty,
      );
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(
        errorLogs,
        contains(
          allOf(
            contains('event=ui.startup_retry.timed_out'),
            contains('attempt=2'),
            contains('errorCode=onboarding_read_timed_out'),
            contains('errorRuntimeType=TimeoutException'),
          ),
        ),
      );
      expect(
        errorLogs.where(
          (line) => line.contains('event=ui.startup_retry.failed'),
        ),
        isEmpty,
      );
      await tester.tap(find.text('Try again'));
      prefs.read!.complete(await SharedPreferences.getInstance());
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      router.dispose();
    },
  );
}
