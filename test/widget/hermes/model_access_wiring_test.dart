// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_access_page.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_picker.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/design_golden_harness.dart';
import '../../unit/features/byoc/fixtures.dart';
import 'package:unboundchat/features/byoc/data/model_access_evidence_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../helpers/model_access_fake.dart';
import '../../helpers/hermes_runtime_fixture.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import '../byoc/byoc_setup_screen_test.dart' show chooseCatalogModel;
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/helper_model_picker_sheet.dart';

Future<void> pumpModelPage(
  WidgetTester tester,
  FakeModelCredentials fake, {
  UnifiedModel? selectedModel,
  UnifiedModel? Function()? readSelection,
}) async {
  prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
  await pumpDesignGolden(
    tickerModeEnabled: true,
    retry: (count, error) => null,
    tester,
    home: const HermesModelAccessPage(gatewayId: 'gw-test'),
    brightness: Brightness.dark,
    formFactor: DesignGoldenFormFactor.mobile,
    overrides: [
      modelAccessEvidenceStoreProvider.overrideWithValue(MemoryModelStore()),
      agentCredentialsClientProvider('gw-test').overrideWithValue(fake.client),
      selectedModelProvider.overrideWith(
        (_) => readSelection?.call() ?? selectedModel,
      ),
      modelsNotifierProvider.overrideWith(SetupModelsNotifier.new),
      hasSavedAgentOpenRouterKeyProvider.overrideWith((_) async => true),
    ],
  );
  if (defaultTargetPlatform != TargetPlatform.iOS &&
      defaultTargetPlatform != TargetPlatform.macOS) {
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesModelAccessPage)),
    );
    await tester.runAsync(
      () => container
          .read(agentCredentialsStatusProvider('gw-test').future)
          .then<void>((_) {}, onError: (Object error, StackTrace stack) {}),
    );
  }
  await tester.pumpAndSettle();
}

/// Reads of the list itself, without the receipt lookups of a retried action.
int _statusReads(FakeModelCredentials fake) => fake.calls
    .where(
      (c) => c.body['command'] == 'status' && !c.body.containsKey('action_id'),
    )
    .length;

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final remove in [false, true]) {
    testWidgets(
      'completed warning retires ${remove ? 'remove' : 'default'} ID',
      (tester) async {
        final fake = FakeModelCredentials();
        await pumpModelPage(tester, fake);
        Future<void> act(String provider) async {
          await tester.tap(
            find.byKey(ValueKey('hermes-model-access-actions-$provider')),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text(remove ? 'Remove' : 'Use by default'));
          await tester.pumpAndSettle();
          if (remove) {
            await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
            await tester.pumpAndSettle();
          }
        }

        final provider = remove ? 'openrouter' : 'openai-codex';
        fake.restartFails = true;
        await act(provider);
        final command = remove ? 'remove' : 'set_default';
        final original = fake.calls
            .lastWhere((c) => c.body['command'] == command)
            .requestId;
        fake.restartFails = false;
        if (remove) {
          await fake.client.setApiKey(
            provider: provider,
            key: 'test-only',
            consent: true,
            requestId: 'ef' * 16,
          );
          final container = ProviderScope.containerOf(
            tester.element(find.byType(HermesModelAccessPage)),
          );
          container.read(agentCredentialsStatusRefresherProvider('gw-test'))();
          await tester.pumpAndSettle();
        } else {
          await act('openrouter');
          expect(fake.defaultProvider, 'openrouter');
        }
        await act(provider);
        expect(
          fake.calls.lastWhere((c) => c.body['command'] == command).requestId,
          isNot(original),
        );
        expect(
          remove
              ? !fake.configured.containsKey(provider)
              : fake.defaultProvider == 'openai-codex',
          isTrue,
        );
      },
    );
  }

  testWidgets(
    'unknown action blocks a different intent until receipt reconciliation',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials();
      await pumpModelPage(tester, fake);
      Future<void> act(String provider) async {
        await tester.tap(
          find.byKey(ValueKey('hermes-model-access-actions-$provider')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Use by default'));
        await tester.pumpAndSettle();
      }

      fake.loseMutationReply = true;
      await act('openai-codex');
      final original = fake.calls
          .lastWhere((c) => c.body['command'] == 'set_default')
          .requestId!;
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesModelAccessPage)),
      );
      container.read(agentCredentialsStatusRefresherProvider('gw-test'))();
      await tester.pumpAndSettle();
      fake.unknownActions.add(original);
      await act('openrouter');
      expect(fake.defaultProvider, 'openai-codex');
      expect(
        fake.calls.where((c) => c.body['command'] == 'set_default'),
        hasLength(1),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_access_default'),
            contains('errorCode=agent_credentials_outcome_unknown'),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
      await tester.pumpAndSettle();
      expect(find.byType(ModelAccessPicker), findsNothing);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_access_reconcile'),
            contains('errorCode=agent_credentials_outcome_unknown'),
          ),
        ),
      );
      fake.unknownActions.clear();
      await act('openrouter');
      expect(fake.defaultProvider, 'openrouter');
      await act('openai-codex');
      expect(fake.defaultProvider, 'openai-codex');
      expect(
        fake.calls
            .lastWhere((c) => c.body['command'] == 'set_default')
            .requestId,
        isNot(original),
      );
      expect(
        fake.calls.where((c) => c.body['action_id'] == original),
        hasLength(3),
      );
    },
  );

  testWidgets(
    'completed uncertain receipt retires before repeating an intent',
    (tester) async {
      final fake = FakeModelCredentials();
      await pumpModelPage(tester, fake);
      Future<void> act() async {
        await tester.tap(
          find.byKey(
            const ValueKey('hermes-model-access-actions-openai-codex'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Use by default'));
        await tester.pumpAndSettle();
      }

      fake.loseMutationReply = true;
      await act();
      final original = fake.calls
          .lastWhere((c) => c.body['command'] == 'set_default')
          .requestId;
      await fake.client.setDefault('openrouter', requestId: 'ef' * 16);
      await act();
      expect(fake.defaultProvider, 'openai-codex');
      expect(
        fake.calls
            .lastWhere((c) => c.body['command'] == 'set_default')
            .requestId,
        isNot(original),
      );
      expect(fake.calls.any((c) => c.body['action_id'] == original), isTrue);
    },
  );

  testWidgets('new verification failure supersedes an older restart failure', (
    tester,
  ) async {
    final fake = FakeModelCredentials();
    await pumpModelPage(tester, fake, selectedModel: setupCatalogModel);
    fake.failure = AgentCredentialsFailure.restartFailed;
    fake.failureCommand = 'set_default';
    await tester.tap(
      find.byKey(const ValueKey('hermes-model-access-actions-openai-codex')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use by default'));
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(
      tester.element(find.byType(HermesModelAccessPage)),
    )!;
    expect(find.text(l.modelAccessRestartFailed), findsOneWidget);
    fake.failure = null;
    fake.verificationState = AgentVerificationState.noCredit;
    await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
    await tester.pumpAndSettle();
    final connect = find.byKey(const ValueKey('hermes-model-connect'));
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await tester.pumpAndSettle();
    expect(find.text(l.modelAccessRestartFailed), findsNothing);
    expect(find.text(l.modelVerifyNoCredit), findsOneWidget);
  });

  for (final reason in AgentVerificationState.values.where(
    (state) => state != AgentVerificationState.verified,
  )) {
    testWidgets(
      'settings preserves ${reason.wire} after a successful restart',
      (tester) async {
        final fake = FakeModelCredentials()..verificationState = reason;
        await pumpModelPage(tester, fake, selectedModel: setupCatalogModel);
        await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
        await tester.pumpAndSettle();
        final connect = find.byKey(const ValueKey('hermes-model-connect'));
        await tester.ensureVisible(connect);
        await tester.tap(connect);
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(HermesModelAccessPage));
        final l = AppLocalizations.of(context)!;
        expect(find.text(l.modelAccessRestartFailed), findsNothing);
        final expected = switch (reason) {
          AgentVerificationState.noCredit => l.modelVerifyNoCredit,
          AgentVerificationState.modelUnavailable =>
            l.modelVerifyModelUnavailable,
          AgentVerificationState.rateLimited => l.modelVerifyRateLimited,
          AgentVerificationState.authFailed => l.modelAccessKeyRejected(
            'OpenRouter',
          ),
          _ => l.modelVerifyNoAnswer,
        };
        expect(find.text(expected), findsOneWidget);
      },
    );
  }

  testWidgets('settings list, default, confirmed remove, add and filter', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials();
    await pumpModelPage(tester, fake);
    expect(find.text('OpenRouter'), findsOneWidget);
    expect(find.text('ChatGPT'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('hermes-model-access-actions-openai-codex')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use by default'));
    await tester.pumpAndSettle();
    expect(fake.defaultProvider, 'openai-codex');
    final menu = find.byKey(
      const ValueKey('hermes-model-access-actions-openrouter'),
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    expect(fake.configured.containsKey('openrouter'), isTrue);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();
    expect(fake.configured.containsKey('openrouter'), isFalse);
    await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
    await tester.pumpAndSettle();
    expect(find.byType(ModelAccessPicker), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('model-access-subscription')));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('model-access-subscription-xai-oauth')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey('model-access-savedOpenRouterKey')),
    );
    await tester.pump();
    final connect = find.byKey(const ValueKey('hermes-model-connect'));
    expect(tester.widget<CtaButton>(connect).onPressed, isNull);
    await chooseCatalogModel(tester);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.agent_credentials.ok'),
          contains('operation=model_access_pick'),
          contains('durationMs='),
        ),
      ),
    );
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await tester.pumpAndSettle();
    expect(find.byType(ModelAccessPicker), findsNothing);
    expect(fake.calls.any((c) => c.body['command'] == 'set_api_key'), isTrue);
    expect(
      fake.calls
          .lastWhere((c) => c.body['command'] == 'set_default')
          .body['model'],
      setupCatalogModel.id,
    );
  });

  testWidgets('management preselects the app model and forwards its ID', (
    tester,
  ) async {
    final fake = FakeModelCredentials();
    await pumpModelPage(tester, fake, selectedModel: setupCatalogModel);
    await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
    await tester.pumpAndSettle();
    expect(find.text(setupCatalogModel.name), findsOneWidget);
    final connect = find.byKey(const ValueKey('hermes-model-connect'));
    expect(tester.widget<CtaButton>(connect).onPressed, isNotNull);
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await tester.pumpAndSettle();
    expect(find.byType(ModelAccessPicker), findsNothing);
    expect(
      fake.calls
          .lastWhere((c) => c.body['command'] == 'set_default')
          .body['model'],
      setupCatalogModel.id,
    );
  });

  testWidgets('dismissed model picker remains required and logs cancellation', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials();
    await pumpModelPage(tester, fake);
    await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('model-access-model'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text(setupCatalogModel.name))).pop();
    await tester.pumpAndSettle();
    final connect = find.byKey(const ValueKey('hermes-model-connect'));
    expect(tester.widget<CtaButton>(connect).onPressed, isNull);
    expect(find.text('Choose a model'), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.agent_credentials.started'),
          contains('operation=model_access_pick'),
        ),
      ),
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.agent_credentials.cancelled'),
          contains('operation=model_access_pick'),
          contains('durationMs='),
        ),
      ),
    );
    expect(fake.calls.any((c) => c.body['command'] == 'set_api_key'), isFalse);
  });

  testWidgets('management other key uses the stock model without a picker', (
    tester,
  ) async {
    final fake = FakeModelCredentials();
    await pumpModelPage(tester, fake);
    await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
    await tester.pumpAndSettle();
    final other = find.byKey(const ValueKey('model-access-apiKey'));
    await tester.ensureVisible(other);
    await tester.tap(other);
    await tester.pump();
    final row = tester.widget<SettingsRow>(
      find.byKey(const ValueKey('model-access-model')),
    );
    expect(row.onTap, isNull);
    expect(row.showChevron, isFalse);
    expect(row.rightText, 'Hermes picks the model for this provider');
    await tester.enterText(
      find.byKey(const ValueKey('model-access-key')),
      'private-key-canary',
    );
    await tester.pump();
    final connect = find.byKey(const ValueKey('hermes-model-connect'));
    expect(tester.widget<CtaButton>(connect).onPressed, isNotNull);
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await tester.pumpAndSettle();
    expect(find.byType(ModelAccessPicker), findsNothing);
    final defaultCall = fake.calls.lastWhere(
      (c) => c.body['command'] == 'set_default',
    );
    expect(defaultCall.body['provider'], 'anthropic');
    expect(defaultCall.body.containsKey('model'), isFalse);
  });

  testWidgets(
    'late catalog selection preselects an untouched management draft',
    (tester) async {
      UnifiedModel? selection;
      final fake = FakeModelCredentials();
      await pumpModelPage(tester, fake, readSelection: () => selection);
      await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
      await tester.pumpAndSettle();
      final connect = find.byKey(const ValueKey('hermes-model-connect'));
      expect(tester.widget<CtaButton>(connect).onPressed, isNull);
      selection = setupCatalogModel;
      ProviderScope.containerOf(
        tester.element(find.byType(ModelAccessPicker)),
      ).invalidate(selectedModelProvider);
      await tester.pumpAndSettle();
      expect(find.text(setupCatalogModel.name), findsOneWidget);
      expect(tester.widget<CtaButton>(connect).onPressed, isNotNull);
    },
  );

  testWidgets(
    'vanished catalog selection stays required and logs its failure',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await pumpModelPage(tester, FakeModelCredentials());
      await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey('model-access-model'));
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
      final picker = find.byType(HelperModelPickerSheet);
      tester
          .widget<HelperModelPickerSheet>(picker)
          .onModelSelected('openRouter:vanished/model');
      Navigator.of(tester.element(picker)).pop();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CtaButton>(
              find.byKey(const ValueKey('hermes-model-connect')),
            )
            .onPressed,
        isNull,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.agent_credentials.failed'),
            contains('operation=model_access_pick'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=model_catalog_provider_errors'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('vanished/model')));
    },
  );

  for (final failure in [
    AgentCredentialsFailure.unreachable,
    AgentCredentialsFailure.unauthorizedDevice,
  ]) {
    testWidgets('settings status $failure is logged and shown', (tester) async {
      final paired = (await tester.runAsync(
        () => runtimeTestFixture(binding: 'gw-test'),
      ))!;
      addTearDown(() async {
        await paired.runtime.close();
        await paired.db.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials()..failure = failure;
      await pumpModelPage(tester, fake);
      expect(logs, contains(contains('operation=model_access_status')));
      expect(
        logs,
        contains(
          contains(
            'errorCode=${failure == AgentCredentialsFailure.unauthorizedDevice ? 'agent_credentials_unauthorized_device' : 'agent_credentials_unreachable'}',
          ),
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesModelAccessPage)),
      );
      final summary = container.listen(
        hermesModelAccessSummaryProvider('gw-test'),
        (_, _) {},
      );
      addTearDown(summary.close);
      expect(
        await tester.runAsync(
          () => container.read(
            agentCredentialsAdministratorProvider('gw-test').future,
          ),
        ),
        isTrue,
      );
      expect(
        container.read(hermesModelAccessSummaryProvider('gw-test')),
        isNull,
      );
      if (failure == AgentCredentialsFailure.unauthorizedDevice) {
        expect(
          logs.where((line) => line.contains('operation=model_access_status')),
          everyElement(
            allOf(
              contains('event=api.agent_credentials.blocked'),
              contains('reason=unauthorized_device'),
            ),
          ),
        );
        expect(
          logs.join(),
          isNot(contains('event=api.agent_credentials.failed')),
        );
      }
      expect(find.text("Couldn't load this section"), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
    });
  }

  for (final remove in [false, true]) {
    testWidgets(
      'settings ${remove ? 'remove' : 'default'} failure is visible and logged',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fake = FakeModelCredentials();
        await pumpModelPage(tester, fake);
        fake.failure = AgentCredentialsFailure.unreachable;
        fake.failureCommand = remove ? 'remove' : 'set_default';
        await tester.tap(
          find.byKey(
            const ValueKey('hermes-model-access-actions-openai-codex'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(remove ? 'Remove' : 'Use by default'));
        await tester.pumpAndSettle();
        if (remove) {
          await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
          await tester.pumpAndSettle();
        }
        expect(find.byType(AppCallout), findsOneWidget);
        expect(find.textContaining("Can't reach your agent"), findsOneWidget);
        expect(
          logs,
          contains(contains('event=api.agent_credentials.degraded')),
        );
        expect(
          logs,
          contains(
            contains(
              remove
                  ? 'operation=model_access_remove'
                  : 'operation=model_access_default',
            ),
          ),
        );
        expect(
          logs,
          contains(contains('errorCode=agent_credentials_unreachable')),
        );
        final request = fake.calls
            .lastWhere(
              (call) =>
                  call.body['command'] == (remove ? 'remove' : 'set_default'),
            )
            .requestId;
        fake.failure = null;
        await tester.tap(
          find.byKey(
            const ValueKey('hermes-model-access-actions-openai-codex'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(remove ? 'Remove' : 'Use by default'));
        await tester.pumpAndSettle();
        if (remove) {
          await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
          await tester.pumpAndSettle();
        }
        expect(
          fake.calls
              .lastWhere(
                (call) =>
                    call.body['command'] == (remove ? 'remove' : 'set_default'),
              )
              .requestId,
          request,
        );
      },
    );
  }

  for (final remove in [false, true]) {
    testWidgets(
      'agent error on ${remove ? 'remove' : 'default'} rereads the status',
      (tester) async {
        final fake = FakeModelCredentials();
        await pumpModelPage(tester, fake);
        final command = remove ? 'remove' : 'set_default';
        fake.failure = AgentCredentialsFailure.remoteFailed;
        fake.failureCommand = command;
        Future<void> act() async {
          await tester.tap(
            find.byKey(
              const ValueKey('hermes-model-access-actions-openai-codex'),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text(remove ? 'Remove' : 'Use by default'));
          await tester.pumpAndSettle();
          if (remove) {
            await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
            await tester.pumpAndSettle();
          }
        }

        final reads = _statusReads(fake);
        await act();
        final l = AppLocalizations.of(
          tester.element(find.byType(HermesModelAccessPage)),
        )!;
        expect(
          find.text(l.modelAccessProblem(l.hermesModelAccessTitle)),
          findsOneWidget,
        );
        expect(find.text(l.modelAccessUnreachable), findsNothing);
        expect(_statusReads(fake), reads + 1);
        await act();
        final ids = fake.calls
            .where((c) => c.body['command'] == command)
            .map((c) => c.requestId)
            .toList();
        expect(ids, hasLength(2));
        expect(ids.first, isNotNull);
        expect(ids.last, ids.first);
      },
    );
  }

  testWidgets('a saved key is listed after its default command fails', (
    tester,
  ) async {
    final fake = FakeModelCredentials()
      ..failure = AgentCredentialsFailure.remoteFailed
      ..failureCommand = 'set_default';
    await pumpModelPage(tester, fake);
    const added = ValueKey('hermes-model-access-actions-anthropic');
    expect(find.byKey(added), findsNothing);
    await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
    await tester.pumpAndSettle();
    final other = find.byKey(const ValueKey('model-access-apiKey'));
    await tester.ensureVisible(other);
    await tester.tap(other);
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('model-access-key')),
      'test-only',
    );
    await tester.pump();
    final reads = _statusReads(fake);
    final connect = find.byKey(const ValueKey('hermes-model-connect'));
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await tester.pumpAndSettle();
    final picker = tester.element(find.byType(ModelAccessPicker));
    final l = AppLocalizations.of(picker)!;
    expect(
      find.text(l.modelAccessProblem(l.hermesModelAccessTitle)),
      findsOneWidget,
    );
    expect(find.text(l.modelAccessUnreachable), findsNothing);
    expect(_statusReads(fake), reads + 1);
    Navigator.of(picker).pop();
    await tester.pumpAndSettle();
    expect(find.byKey(added), findsOneWidget);
  });

  for (final (late, rereads) in [
    (AgentCredentialsFailure.remoteFailed, 1),
    (AgentCredentialsFailure.outcomeUnknown, 1),
    (AgentCredentialsFailure.invalidShape, 1),
    (AgentCredentialsFailure.timedOut, 0),
    (AgentCredentialsFailure.keyRejected, 0),
    (null, 0),
  ]) {
    testWidgets(
      'key command ending with ${late?.name ?? 'success'} after leaving the '
      'add page rereads the list $rereads times',
      (tester) async {
        final gate = Completer<void>();
        final fake = FakeModelCredentials()..mutationGate = gate;
        await pumpModelPage(tester, fake);
        const added = ValueKey('hermes-model-access-actions-anthropic');
        await tester.tap(find.byKey(const ValueKey('hermes-model-access-add')));
        await tester.pumpAndSettle();
        final other = find.byKey(const ValueKey('model-access-apiKey'));
        await tester.ensureVisible(other);
        await tester.tap(other);
        await tester.pump();
        await tester.enterText(
          find.byKey(const ValueKey('model-access-key')),
          'test-only',
        );
        await tester.pump();
        final connect = find.byKey(const ValueKey('hermes-model-connect'));
        await tester.ensureVisible(connect);
        await tester.tap(connect);
        await tester.pump();
        await tester.pump();
        expect(fake.calls.last.body['command'], 'set_api_key');
        final reads = _statusReads(fake);
        Navigator.of(tester.element(find.byType(ModelAccessPicker))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(ModelAccessPicker), findsNothing);
        expect(find.byKey(added), findsNothing);
        expect(_statusReads(fake), reads);
        if (late == null) {
          gate.complete();
        } else {
          // Hermes wrote the key; only its answer is a failure.
          if (rereads > 0) fake.configured['anthropic'] = 'api_key';
          gate.completeError(AgentCredentialsException(late));
        }
        await tester.pumpAndSettle();
        expect(_statusReads(fake), reads + rereads);
        expect(find.byKey(added), rereads > 0 ? findsOneWidget : findsNothing);
        expect(
          find.byKey(const ValueKey('hermes-model-access-actions-openrouter')),
          findsOneWidget,
        );
        expect(find.byType(AppCallout), findsNothing);
        expect(
          fake.calls.where((c) => c.body['command'] == 'set_api_key'),
          hasLength(1),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a command that finishes after leaving refreshes status safely', (
    tester,
  ) async {
    final fake = FakeModelCredentials();
    await pumpModelPage(tester, fake);
    final page = tester.element(find.byType(HermesModelAccessPage));
    final container = ProviderScope.containerOf(page);
    final status = container.listen(
      agentCredentialsStatusProvider('gw-test'),
      (previous, next) {},
    );
    addTearDown(status.close);
    fake.mutationGate = Completer<void>();
    await tester.tap(
      find.byKey(const ValueKey('hermes-model-access-actions-openai-codex')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use by default'));
    await tester.pumpAndSettle();
    unawaited(
      Navigator.of(page).pushReplacement<void, void>(
        MaterialPageRoute(builder: (_) => const Scaffold(body: SizedBox())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(HermesModelAccessPage), findsNothing);
    fake.mutationGate!.complete();
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => container.read(agentCredentialsStatusProvider('gw-test').future),
    );
    expect(
      container
          .read(agentCredentialsStatusProvider('gw-test'))
          .requireValue
          .defaultProvider,
      'openai-codex',
    );
    expect(tester.takeException(), isNull);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets('$platform blocks model screens and setup policy', (
      tester,
    ) async {
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = previousPlatform);
      final fake = FakeModelCredentials();
      await pumpModelPage(tester, fake);
      expect(
        find.byKey(const ValueKey('hermes-model-access-add')),
        findsNothing,
      );
      expect(fake.calls, isEmpty);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(agentSetupOfferedProvider), isFalse);
      debugDefaultTargetPlatformOverride = previousPlatform;
    });
  }
}
