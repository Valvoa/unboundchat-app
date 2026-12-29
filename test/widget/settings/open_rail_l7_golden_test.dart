// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/features/settings/data/stats_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/providers/stats_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/chatgpt_subscription_screen.dart';
import 'package:unboundchat/features/settings/data/providers/chatgpt_subscription_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/big_code.dart';
import 'package:unboundchat/features/settings/presentation/screens/log_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/helper_models_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/helper_model_picker_sheet.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/stats_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/budget_settings_sheet.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_settings_sheet.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/self_hosted_endpoints_screen.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_cleanup_service.dart'
    show LogCleanupService, LogStats;
import 'package:unboundchat/services/logging/performance_models.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    show logCleanupServiceProvider;
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart' show initTestPreferences;
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

class _GoldenBudget extends BudgetNotifier {
  @override
  CostReservationTotals get pendingSpend => const CostReservationTotals();

  @override
  double get dailySpend => .42;

  @override
  double get weeklySpend => 2.16;

  @override
  double get monthlySpend => 3.42;
}

class _GoldenStorage extends SecureStorageService {
  @override
  Future<String?> readCodexCredentials() async => null;
}

class _GoldenChatGptController extends ChatGptSubscriptionController {
  _GoldenChatGptController(super.ref, {this.connected = false});

  final bool connected;

  @override
  Future<bool> isConnected() async => connected;

  @override
  Future<ChatGptLoginChallenge> beginLogin() async => ChatGptLoginChallenge(
    userCode: 'ABCD-1234',
    verificationUri: Uri.parse('https://example.test/device'),
  );

  @override
  Future<void> finishLogin() => Completer<void>().future;

  @override
  void cancelLogin() {}
}

class _GoldenEndpointRepository extends SelfHostedEndpointRepository {
  _GoldenEndpointRepository() : super(secureStorage: _GoldenStorage());

  @override
  Future<String?> getApiKey(String endpointId) async => null;
}

class _GoldenEndpoints extends SelfHostedEndpointsNotifier {
  @override
  Future<List<SelfHostedEndpoint>> build() async => [
    SelfHostedEndpoint(
      id: 'local-model-server',
      name: 'Local model server with a representative long label',
      baseUrl: 'http://127.0.0.1:11434/v1',
      createdAt: DateTime(2026),
    ),
    SelfHostedEndpoint(
      id: 'offline-server',
      name: 'Offline server',
      baseUrl: 'https://models.example.test/v1',
      isEnabled: false,
      createdAt: DateTime(2026),
    ),
  ];
}

class _GoldenLogCleanup extends LogCleanupService {
  @override
  Future<LogStats> getLogStats() async => LogStats.empty();
}

class _GoldenLogger implements AppLogger {
  @override
  Future<String> describeLogSources() async => 'device';

  @override
  Future<String> getLogContent({int? tailChars}) async =>
      '[2026-09-28] INFO app opened\n[2026-09-28] WARN retry';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GoldenPerformanceMonitor extends PerformanceMonitorService {
  @override
  PerformanceStats getSessionStats() => PerformanceStats.empty;

  @override
  void updateConfig(PerformanceConfig config) {}

  @override
  void dispose() {}
}

class _KeyRepository implements ApiKeyRepository {
  const _KeyRepository(this.hasKey, {this.validation});

  final bool hasKey;
  final Future<ApiKeyValidationResult>? validation;

  @override
  Future<bool> hasApiKey(ApiProvider provider) async => hasKey;

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) => validation ?? Future.value(const ApiKeyValid());

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {}

  @override
  Future<void> deleteApiKey(ApiProvider provider) async {}

  @override
  Future<String?> getApiKey(ApiProvider provider) async => null;

  @override
  Future<List<ApiKey>> getConfiguredKeys() async => const [];
}

class _GoldenLockService extends AppLockService {
  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.pin),
    isResolved: true,
  );

  @override
  Future<int> getPinLength() async => 6;
}

class _WrongLockService extends _GoldenLockService {
  @override
  Future<bool> unlock({
    String? pin,
    bool biometricAuthenticated = false,
  }) async => false;
}

final _chartToday = DateTime(2026, 9, 28);
final _stats = UsageStats(
  totalConversations: 17,
  totalMessages: 198,
  bookmarkedCount: 6,
  totalTokens: 178480,
  messagesByRole: const {},
  messagesByModel: const {},
  conversationsByDate: {
    for (var day = 0; day < 7; day++)
      _chartToday.add(Duration(days: day - 6)): [6, 11, 4, 14, 9, 3, 8][day],
  },
  tokensByProvider: const {
    'openrouter': ProviderTokenStats(totalTokens: 71),
    'openai': ProviderTokenStats(totalTokens: 14),
    'google': ProviderTokenStats(totalTokens: 9),
    'self-hosted': ProviderTokenStats(totalTokens: 6),
  },
);

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('API key idle $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            apiKeyRepositoryProvider.overrideWithValue(
              const _KeyRepository(false),
            ),
          ],
          home: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
        );
        await expectLater(
          find.byType(ApiKeySetupScreen),
          matchesGoldenFile(
            'goldens/api_key_idle_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('API key busy and error $brightness $formFactor', (
        tester,
      ) async {
        final validation = Completer<ApiKeyValidationResult>();
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
            apiKeyRepositoryProvider.overrideWithValue(
              _KeyRepository(false, validation: validation.future),
            ),
          ],
          home: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
        );
        await tester.enterText(find.byType(TextField), 'sk-or-test-key-12345');
        await tester.tap(find.text('Save & Validate'));
        await tester.pump();
        await expectLater(
          find.byType(ApiKeySetupScreen),
          matchesGoldenFile(
            'goldens/api_key_busy_${brightness.name}_${formFactor.name}.png',
          ),
        );

        validation.complete(const ApiKeyInvalid('Invalid key'));
        await tester.pump();
        await expectLater(
          find.byType(ApiKeySetupScreen),
          matchesGoldenFile(
            'goldens/api_key_error_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('API key configured $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            apiKeyRepositoryProvider.overrideWithValue(
              const _KeyRepository(true),
            ),
          ],
          home: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
        );
        await expectLater(
          find.byType(ApiKeySetupScreen),
          matchesGoldenFile(
            'goldens/api_key_configured_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('lock screen $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            appLockServiceProvider.overrideWith(_GoldenLockService.new),
          ],
          home: LockScreen(onUnlock: () {}),
        );
        await expectLater(
          find.byType(LockScreen),
          matchesGoldenFile(
            'goldens/lock_screen_enter_${brightness.name}_${formFactor.name}.png',
          ),
        );
        if (brightness == Brightness.light &&
            formFactor == DesignGoldenFormFactor.mobile) {
          for (final digit in '123'.split('')) {
            await tester.tap(find.text(digit));
            await tester.pump();
          }
          await tester.pump(const Duration(milliseconds: 250));
          await expectLater(
            find.byType(LockScreen),
            matchesGoldenFile('goldens/lock_screen_entered_light_mobile.png'),
          );
        }
      });

      testWidgets('wrong PIN $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          tickerModeEnabled: true,
          overrides: [
            appLockServiceProvider.overrideWith(_WrongLockService.new),
          ],
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: false),
              child: LockScreen(onUnlock: () {}),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 2));
        for (final digit in '123456'.split('')) {
          await tester.tap(find.text(digit));
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 460));
        await expectLater(
          find.byType(LockScreen),
          matchesGoldenFile(
            'goldens/lock_screen_wrong_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
      });

      testWidgets('app lock $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            appLockServiceProvider.overrideWith(_GoldenLockService.new),
          ],
          home: const AppLockSettingsScreen(),
        );
        await expectLater(
          find.byType(AppLockSettingsScreen),
          matchesGoldenFile(
            'goldens/app_lock_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('usage stats $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            usageStatsProvider.overrideWith((ref) => _stats),
            openRouterBalanceProvider.overrideWith(
              (ref) => const OpenRouterBalance(
                limitRemaining: 18.64,
                usage: 3.42,
                usageDaily: .42,
                usageWeekly: 2.16,
                usageMonthly: 3.42,
                isFreeTier: false,
              ),
            ),
          ],
          home: StatsScreen(chartToday: _chartToday),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(ListView), findsOneWidget);
        expect(find.text('OVERVIEW'), findsOneWidget);
        await expectLater(
          find.byType(StatsScreen),
          matchesGoldenFile(
            'goldens/stats_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('budget $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: BudgetSettingsSheet(
                budget: const BudgetSettings(
                  dailyLimit: 1,
                  weeklyLimit: 5,
                  monthlyLimit: 10,
                  isResolved: true,
                ),
                notifier: _GoldenBudget(),
              ),
            ),
          ),
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/budget_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('model settings $brightness $formFactor', (tester) async {
        await initTestPreferences();
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: overrides,
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: const ModelSettingsSheet(
                model: testModelGpt4o,
                asPane: true,
              ),
            ),
          ),
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/model_settings_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('ChatGPT account $brightness $formFactor', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            codexAuthProvider.overrideWithValue(
              CodexAuthService(storage: _GoldenStorage()),
            ),
          ],
          home: const ChatGptSubscriptionScreen(),
        );
        await expectLater(
          find.byType(ChatGptSubscriptionScreen),
          matchesGoldenFile(
            'goldens/chatgpt_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('ChatGPT device code $brightness $formFactor', (
        tester,
      ) async {
        const launcher = MethodChannel('plugins.flutter.io/url_launcher');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(launcher, (_) async => true);
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(launcher, null),
        );
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            chatGptSubscriptionControllerProvider.overrideWith(
              (ref) => _GoldenChatGptController(ref),
            ),
          ],
          home: const ChatGptSubscriptionScreen(),
        );
        await tester.pump();
        await tester.tap(find.text('Sign In'));
        await tester.pump();
        expect(find.byType(BigCode), findsOneWidget);
        await expectLater(
          find.byType(ChatGptSubscriptionScreen),
          matchesGoldenFile(
            'goldens/chatgpt_code_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      if (brightness == Brightness.light &&
          formFactor == DesignGoldenFormFactor.mobile) {
        testWidgets('ChatGPT connected light mobile', (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              chatGptSubscriptionControllerProvider.overrideWith(
                (ref) => _GoldenChatGptController(ref, connected: true),
              ),
            ],
            home: const ChatGptSubscriptionScreen(),
          );
          await tester.pump();
          await expectLater(
            find.byType(ChatGptSubscriptionScreen),
            matchesGoldenFile('goldens/chatgpt_connected_light_mobile.png'),
          );
        });
      }

      testWidgets('add endpoint $brightness $formFactor', (tester) async {
        await initTestPreferences();
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: overrides,
          home: const EditEndpointScreen(),
        );
        await expectLater(
          find.byType(EditEndpointScreen),
          matchesGoldenFile(
            'goldens/add_endpoint_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('edit endpoint $brightness $formFactor', (tester) async {
        await initTestPreferences();
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            selfHostedEndpointRepositoryProvider.overrideWithValue(
              _GoldenEndpointRepository(),
            ),
          ],
          home: EditEndpointScreen(
            endpoint: SelfHostedEndpoint(
              id: 'golden-endpoint',
              name: 'Local model server',
              baseUrl: 'http://127.0.0.1:11434/v1',
              createdAt: DateTime(2026),
            ),
          ),
        );
        await expectLater(
          find.byType(EditEndpointScreen),
          matchesGoldenFile(
            'goldens/edit_endpoint_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('log settings $brightness $formFactor', (tester) async {
        await initTestPreferences();
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            appLoggerProvider.overrideWithValue(_GoldenLogger()),
            logCleanupServiceProvider.overrideWithValue(_GoldenLogCleanup()),
            performanceMonitorServiceProvider.overrideWithValue(
              _GoldenPerformanceMonitor(),
            ),
          ],
          home: const LogSettingsScreen(),
        );
        await expectLater(
          find.byType(LogSettingsScreen),
          matchesGoldenFile(
            'goldens/log_settings_${brightness.name}_${formFactor.name}.png',
          ),
        );

        final l10n = AppLocalizations.of(
          tester.element(find.byType(LogSettingsScreen)),
        )!;
        await tester.scrollUntilVisible(
          find.text(l10n.viewLogs),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text(l10n.viewLogs));
        await tester.pump();
        await expectLater(
          find.byType(LogSettingsScreen),
          matchesGoldenFile(
            'goldens/log_preview_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('self-hosted endpoints $brightness $formFactor', (
        tester,
      ) async {
        var generation = 0;
        late StateSetter redraw;
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            selfHostedEndpointsProvider.overrideWith(_GoldenEndpoints.new),
          ],
          home: StatefulBuilder(
            builder: (context, setState) {
              redraw = setState;
              return SelfHostedEndpointsScreen(key: ValueKey(generation));
            },
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pumpAndSettle();
        final endpointsState = ProviderScope.containerOf(
          tester.element(find.byType(SelfHostedEndpointsScreen)),
        ).read(selfHostedEndpointsProvider);
        expect(endpointsState, isA<AsyncData<List<SelfHostedEndpoint>>>());
        expect(endpointsState.value, hasLength(2));
        // Capture the resolved list, not the initial async loading frame.
        redraw(() => generation++);
        await tester.pump();
        await expectLater(
          find.byType(SelfHostedEndpointsScreen),
          matchesGoldenFile(
            'goldens/self_hosted_${brightness.name}_${formFactor.name}.png',
          ),
        );
        expect(find.textContaining('Local model server'), findsOneWidget);
      });

      testWidgets('helper models $brightness $formFactor', (tester) async {
        await initTestPreferences();
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: overrides,
          home: const HelperModelsScreen(),
        );
        await expectLater(
          find.byType(HelperModelsScreen),
          matchesGoldenFile(
            'goldens/helper_models_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('helper picker $brightness $formFactor', (tester) async {
        await initTestPreferences();
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final (overrides: overrides, db: db) = createTestOverrides(
          models: [
            for (var i = 0; i < 26; i++)
              UnifiedModel(
                id: 'representative/model-$i',
                name: i == 3
                    ? 'A deliberately long helper model name for layout stress'
                    : 'Representative model ${i + 1}',
                provider: ApiProviderType.openRouter,
                contextLength: 128000,
              ),
          ],
        );
        addTearDown(db.close);
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: overrides,
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.surface,
              body: HelperModelPickerSheet(
                scrollController: scrollController,
                selectedModelKey: null,
                title: 'Select helper model',
                hint: 'Representative models',
                onModelSelected: (_) {},
              ),
            ),
          ),
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/helper_picker_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }

  testWidgets('lock screen RTL light mobile', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [appLockServiceProvider.overrideWith(_GoldenLockService.new)],
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: LockScreen(onUnlock: () {}),
      ),
    );
    await expectLater(
      find.byType(LockScreen),
      matchesGoldenFile('goldens/lock_screen_rtl_light_mobile.png'),
    );
  });
}
