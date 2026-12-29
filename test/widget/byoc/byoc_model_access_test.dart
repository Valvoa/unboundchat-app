// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_access_page.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_sign_in_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_picker.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/model_access_fake.dart';
import '../../helpers/hermes_runtime_fixture.dart';
import '../../unit/features/byoc/fixtures.dart';
import 'byoc_setup_screen_test.dart'
    show pumpSetup, loadPreviewFonts, chooseCatalogModel;

void main() {
  setUpAll(loadPreviewFonts);
  testWidgets('setup preselects the app OpenRouter model', (tester) async {
    final controller = SetupFixture().controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: false);
    await pumpSetup(
      tester,
      controller,
      hasSavedKey: true,
      selectedModel: setupCatalogModel,
    );
    expect(find.text(setupCatalogModel.name), findsOneWidget);
    final next = find.byKey(const ValueKey('byoc-model-continue'));
    expect(tester.widget<CtaButton>(next).onPressed, isNotNull);
    await tester.ensureVisible(next);
    await tester.tap(next);
    await tester.pumpAndSettle();
    expect(controller.modelChoice!.modelId, setupCatalogModel.id);
  });

  test(
    'draft requires an OpenRouter model and preserves it across providers',
    () {
      final draft = ModelAccessDraft(
        hasSavedOpenRouterKey: true,
        selectedModel: setupDirectModel,
      );
      addTearDown(draft.dispose);
      expect(draft.model, isNull);
      expect(draft.complete, isFalse);
      draft.model = setupCatalogModel;
      expect(draft.complete, isTrue);
      draft.kind = ModelAccessKind.apiKey;
      expect(draft.modelId, isNull);
      expect(draft.complete, isFalse);
      draft.key.text = 'private-canary';
      expect(draft.complete, isTrue);
      draft.kind = ModelAccessKind.savedOpenRouterKey;
      expect(draft.modelId, setupCatalogModel.id);
      expect(draft.key.text, isEmpty);
      expect(draft.complete, isTrue);
    },
  );

  for (final restartFailed in [false, true]) {
    testWidgets(
      'setup refreshes observed model status; restartFailed=$restartFailed',
      (tester) async {
        const id = '1234567890abcdef1234567890abcdef';
        const binding = 'gw-byoc-$id';
        // Completed BYOC pairing pins signed administrator membership before
        // model delivery. Keep the real role provider in this refresh test.
        final paired = (await tester.runAsync(
          () => runtimeTestFixture(binding: binding),
        ))!;
        addTearDown(() async {
          await paired.runtime.close();
          await paired.db.close();
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fake = FakeModelCredentials()
          ..configured.clear()
          ..defaultProvider = null;
        final initialStatus = Completer<Map<String, dynamic>>();
        var statusCalls = 0;
        late ProviderContainer container;
        final client = HermesAgentCredentialsClient(
          onMutationApplied: () => container.read(
            agentCredentialsStatusRefresherProvider(binding),
          )(),
          encryptedConnectorAvailable: () => true,
          requireCurrent: () {},
          readOpenRouterKey: () async => null,
          request: (body, {requestId}) async {
            if (body['command'] == 'status' && ++statusCalls == 1) {
              return initialStatus.future;
            }
            final result = await fake.request(body, requestId: requestId);
            if (body['command'] == 'set_default' && restartFailed) {
              return {...result, 'state': 'applied_restart_failed'};
            }
            return result;
          },
        );
        container = ProviderContainer(
          overrides: [
            agentCredentialsClientProvider(binding).overrideWithValue(client),
          ],
        );
        addTearDown(container.dispose);
        final observedSummary = container.listen(
          hermesModelAccessSummaryProvider(binding),
          (_, _) {},
        );
        final observedStatus = container.listen(
          agentCredentialsStatusProvider(binding),
          (_, _) {},
        );
        addTearDown(observedSummary.close);
        addTearDown(observedStatus.close);
        expect(observedSummary.read(), isNull);
        expect(
          await tester.runAsync(
            () => container.read(
              agentCredentialsAdministratorProvider(binding).future,
            ),
          ),
          isTrue,
        );
        initialStatus.complete({
          'command': 'status',
          'providers': [],
          'default_provider': null,
          'default_model': null,
        });
        await tester.pump();
        expect(
          container.read(hermesModelAccessSummaryProvider(binding)),
          isA<HermesModelAccessMissing>(),
        );
        final fixture = SetupFixture();
        fixture.store.state = ProvisioningState(
          plan: ProvisioningPlan(
            operationId: id,
            provider: ByocProvider.hetzner,
            location: 'fsn1',
            serverType: 'cx23',
            image: '1',
          ),
          phase: ProvisioningPhase.done,
          firewallId: '1',
          serverId: '2',
        );
        await fixture.modelStore.save(
          id,
          const ModelAccessChoice(
            kind: ModelAccessKind.openRouterKey,
            provider: 'openrouter',
            modelId: 'representative/model',
            requestId: id,
            // Distinct mutations need distinct IDs, as in production setup.
            defaultRequestId: 'abcdef1234567890abcdef1234567890',
          ),
        );
        await fixture.modelStore.saveKey(id, 'private-setup-key');
        final controller = fixture.controller(modelClient: client);
        addTearDown(controller.dispose);
        await controller.initialize();
        await tester.pumpAndSettle();
        expect(statusCalls, greaterThanOrEqualTo(2));
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: HermesModelAccessPage(gatewayId: binding),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('OpenRouter'), findsOneWidget);
        expect(find.text('No model is connected'), findsNothing);
        expect(
          container.read(hermesModelAccessSummaryProvider(binding)),
          isA<HermesModelAccessReady>(),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('operation=model_status_refresh'),
              contains('providerCount=1'),
              contains('hasDefaultProvider=true'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-setup-key')));
      },
    );
  }

  testWidgets('status refresh logs an unavailable status without secrets', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        agentCredentialsClientProvider(
          'gw-test',
        ).overrideWithValue(fake.client),
      ],
    );
    addTearDown(container.dispose);
    final observed = container.listen(
      agentCredentialsStatusProvider('gw-test'),
      (_, _) {},
    );
    addTearDown(observed.close);
    await tester.pump();
    fake.failureCommand = 'status';
    fake.failure = AgentCredentialsFailure.unreachable;
    container.read(agentCredentialsStatusRefresherProvider('gw-test'))();
    await tester.pumpAndSettle();
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.agent_credentials.degraded'),
          contains('operation=model_status_refresh'),
          contains('providerCount=2'),
          contains('hasDefaultProvider=true'),
          contains('errorCode=agent_credentials_unreachable'),
        ),
      ),
    );
  });

  testWidgets('restarted model failure offers Retry without a cloud token', (
    tester,
  ) async {
    final fixture = SetupFixture();
    final fake = FakeModelCredentials()
      ..failureCommand = 'set_api_key'
      ..failure = AgentCredentialsFailure.unsupportedProvider;
    final first = fixture.controller(modelClient: fake.client);
    await first.initialize();
    first.choose(CloudChoice.hetzner);
    await first.validateToken('cloud-canary', remember: false);
    await first.selectModelAccess(
      kind: ModelAccessKind.openRouterKey,
      providerId: 'openrouter',
      modelId: 'representative/model',
      key: 'key-canary',
    );
    await first.confirmCreate(confirmed: true);
    first.dispose();
    final restored = fixture.controller(modelClient: fake.client);
    addTearDown(restored.dispose);
    await pumpSetup(tester, restored);
    expect(restored.needsToken, isTrue);
    expect(restored.needsModelAccess, isTrue);
    final retry = find.byKey(const ValueKey('byoc-retry'));
    expect(retry, findsOneWidget);
    fake.failure = null;
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(restored.stage, SetupStage.done);
    expect(fixture.cloud.serverCreates, 1);
    expect(restored.needsToken, isTrue);
  });

  for (final saved in [false, true]) {
    testWidgets('step 2 choices, saved key=$saved; Continue needs a key', (
      tester,
    ) async {
      final fixture = SetupFixture();
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: true);
      await pumpSetup(tester, controller, hasSavedKey: saved);
      expect(find.byType(ModelAccessPicker), findsOneWidget);
      expect(
        find.byKey(const ValueKey('model-access-savedOpenRouterKey')),
        saved ? findsOneWidget : findsNothing,
      );
      final next = find.byKey(const ValueKey('byoc-model-continue'));
      expect(tester.widget<CtaButton>(next).onPressed, isNull);
      expect(find.text('Choose a model'), findsOneWidget);
      if (!saved) {
        await tester.enterText(
          find.byKey(const ValueKey('model-access-key')),
          'key-canary',
        );
        await tester.pump();
        expect(tester.widget<CtaButton>(next).onPressed, isNull);
      }
      await chooseCatalogModel(tester);
      expect(tester.widget<CtaButton>(next).onPressed, isNotNull);
      for (final kind in [
        ModelAccessKind.subscription,
        ModelAccessKind.apiKey,
        ModelAccessKind.openRouterKey,
      ]) {
        final choice = find.byKey(ValueKey('model-access-${kind.name}'));
        await tester.ensureVisible(choice);
        await tester.tap(choice);
        await tester.pump();
        expect(
          tester
              .widget<ModelAccessPicker>(find.byType(ModelAccessPicker))
              .draft
              .kind,
          kind,
        );
      }
    });
  }

  for (final kind in [
    ModelAccessKind.openRouterKey,
    ModelAccessKind.subscription,
    ModelAccessKind.apiKey,
  ]) {
    testWidgets('full ${kind.name} path to done', (tester) async {
      final fake = FakeModelCredentials()..authorized = true;
      final fixture = SetupFixture();
      final controller = fixture.controller(modelClient: fake.client);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: true);
      await pumpSetup(tester, controller);
      if (kind == ModelAccessKind.subscription) {
        final choice = find.byKey(const ValueKey('model-access-subscription'));
        await tester.ensureVisible(choice);
        await tester.tap(choice);
      } else {
        if (kind == ModelAccessKind.apiKey) {
          final other = find.byKey(const ValueKey('model-access-apiKey'));
          await tester.ensureVisible(other);
          await tester.tap(other);
          await tester.pump();
          final provider = find.byKey(
            const ValueKey('model-access-provider-anthropic'),
          );
          await tester.ensureVisible(provider);
          await tester.tap(provider);
          await tester.pump();
        }
        await tester.enterText(
          find.byKey(const ValueKey('model-access-key')),
          'key-canary',
        );
      }
      await tester.pump();
      if (kind == ModelAccessKind.openRouterKey) {
        await chooseCatalogModel(tester);
      }
      final next = find.byKey(const ValueKey('byoc-model-continue'));
      await tester.ensureVisible(next);
      await tester.tap(next);
      await tester.pumpAndSettle();
      final create = find.byKey(const ValueKey('byoc-confirm-create'));
      await tester.ensureVisible(create);
      await tester.tap(create);
      await tester.pumpAndSettle();
      expect(controller.stage, SetupStage.done);
      final defaultCall = fake.calls.lastWhere(
        (c) => c.body['command'] == 'set_default',
      );
      expect(
        defaultCall.body['model'],
        kind == ModelAccessKind.openRouterKey ? setupCatalogModel.id : isNull,
      );
      expect(fixture.modelStore.keys, isEmpty);
      expect(find.byKey(const ValueKey('byoc-done')), findsOneWidget);
    });
  }

  testWidgets(
    'restart resumes the saved pasted key, shows done and erases it',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = SetupFixture();
      final fake = FakeModelCredentials()
        ..failureCommand = 'set_api_key'
        ..failure = AgentCredentialsFailure.unreachable;
      final first = fixture.controller(modelClient: fake.client);
      await first.initialize();
      first.choose(CloudChoice.hetzner);
      await first.validateToken('cloud-canary', remember: true);
      await first.selectModelAccess(
        kind: ModelAccessKind.openRouterKey,
        providerId: 'openrouter',
        modelId: 'representative/model',
        key: 'pasted-key-canary',
      );
      final creating = first.confirmCreate(confirmed: true);
      // Flush setup work before advancing the retry timer's fake clock.
      await tester.pump();
      await tester.pump(first.modelDelivery!.pollInterval);
      await creating;
      await pumpSetup(tester, first);
      final id = first.operationId!;
      final request = fixture.modelStore.choices[id]!.requestId;
      final writes = fake.calls.where(
        (call) => call.body['command'] == 'set_api_key',
      );
      expect(writes, hasLength(2));
      expect(writes.map((call) => call.requestId), everyElement(request));
      expect(logs, contains(contains('operation=model_access_retry')));
      expect(fixture.modelStore.keys[id], 'pasted-key-canary');
      expect(logs, contains(contains('event=api.agent_credentials.degraded')));
      await tester.pumpWidget(const SizedBox.shrink());
      first.dispose();
      fake.failure = null;
      final resumed = fixture.controller(modelClient: fake.client);
      addTearDown(resumed.dispose);
      await pumpSetup(tester, resumed);
      expect(find.byKey(const ValueKey('byoc-done')), findsOneWidget);
      expect(fixture.modelStore.keys.containsKey(id), isFalse);
      expect(
        fake.calls
            .lastWhere((call) => call.body['command'] == 'set_api_key')
            .requestId,
        request,
      );
      expect(logs.join(), isNot(contains('pasted-key-canary')));
    },
  );

  for (final failure in [
    AgentCredentialsFailure.keyRejected,
    AgentCredentialsFailure.unreachable,
    AgentCredentialsFailure.oauthFailed,
    AgentCredentialsFailure.restartFailed,
    AgentCredentialsFailure.unsupportedProvider,
    AgentCredentialsFailure.unauthorizedDevice,
  ]) {
    testWidgets('$failure is visible and logged', (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials()
        ..failureCommand = 'set_api_key'
        ..failure = failure;
      final fixture = SetupFixture();
      final controller = fixture.controller(modelClient: fake.client);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: true);
      await controller.selectModelAccess(
        kind: ModelAccessKind.openRouterKey,
        providerId: 'openrouter',
        modelId: 'representative/model',
        key: 'key-canary',
      );
      final creating = controller.confirmCreate(confirmed: true);
      await tester.pump();
      if (failure == AgentCredentialsFailure.unreachable) {
        await tester.pump(controller.modelDelivery!.pollInterval);
      }
      await creating;
      await pumpSetup(tester, controller);
      final writes = fake.calls.where(
        (call) => call.body['command'] == 'set_api_key',
      );
      expect(
        writes,
        hasLength(failure == AgentCredentialsFailure.unreachable ? 2 : 1),
      );
      expect(
        writes.map((call) => call.requestId),
        everyElement(controller.modelChoice!.requestId),
      );
      expect(
        logs.where((line) => line.contains('operation=model_access_retry')),
        hasLength(failure == AgentCredentialsFailure.unreachable ? 1 : 0),
      );
      expect(controller.modelDelivery!.failure, failure);
      expect(
        controller.stage,
        failure == AgentCredentialsFailure.keyRejected
            ? SetupStage.model
            : failure == AgentCredentialsFailure.restartFailed
            ? SetupStage.done
            : SetupStage.create,
      );
      final expected = switch (failure) {
        AgentCredentialsFailure.unreachable => (
          'degraded',
          'agent_credentials_unreachable',
        ),
        AgentCredentialsFailure.restartFailed => (
          'degraded',
          'agent_credentials_restart_failed',
        ),
        AgentCredentialsFailure.unauthorizedDevice => (
          'blocked',
          'agent_credentials_unauthorized_device',
        ),
        _ => ('failed', 'provider_authentication_failed'),
      };
      final terminal = logs.where(
        (line) =>
            line.contains('operation=model_access_delivery ') &&
            !line.contains('event=api.agent_credentials.started'),
      );
      expect(terminal, hasLength(1));
      expect(
        terminal.single,
        allOf(
          contains('event=api.agent_credentials.${expected.$1}'),
          contains('errorCode=${expected.$2}'),
        ),
      );
      expect(logs.join(), isNot(contains('key-canary')));
      expect(logs.join(), isNot(contains('provider_timeout')));
      expect(
        logs.join(),
        isNot(contains('performance.bounded_operation.failed')),
      );
    });
  }

  testWidgets('expired code then a new code; refused host is logged', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials()..expired = true;
    final fixture = SetupFixture();
    final controller = fixture.controller(modelClient: fake.client);
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: true);
    await controller.selectModelAccess(
      kind: ModelAccessKind.subscription,
      providerId: 'openai-codex',
    );
    await controller.confirmCreate(confirmed: true);
    await pumpSetup(tester, controller);
    expect(controller.modelDelivery!.expired, isTrue);
    expect(find.text('Get a new code'), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.agent_credentials.failed'),
          contains('reason=oauth_expired'),
        ),
      ),
    );
    fake.expired = false;
    fake.authorized = true;
    final open = find.byKey(const ValueKey('model-sign-in-open'));
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(fake.starts, 2);
    expect(controller.stage, SetupStage.done);
  });
  for (final mode in ['refused_uri', 'clipboard', 'cancel']) {
    testWidgets('pending sign-in $mode is safe and logged', (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials();
      if (mode == 'refused_uri') {
        fake.verificationUri = 'https://evil.example/device';
      }
      final fixture = SetupFixture();
      final controller = fixture.controller(modelClient: fake.client);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: true);
      await controller.selectModelAccess(
        kind: ModelAccessKind.subscription,
        providerId: 'openai-codex',
      );
      unawaited(controller.confirmCreate(confirmed: true));
      await pumpSetup(tester, controller, reducedMotion: true);
      final card = tester.widget<ModelSignInCard>(find.byType(ModelSignInCard));
      if (mode == 'refused_uri') {
        card.onOpenPage();
        await tester.pumpAndSettle();
        expect(logs, contains(contains('event=api.agent_credentials.failed')));
        expect(logs.join(), isNot(contains('evil.example')));
        expect(fake.cancels, 1);
      } else if (mode == 'clipboard') {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              throw PlatformException(code: 'clipboard_unavailable');
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        card.onCopyCode!();
        await tester.pumpAndSettle();
        expect(logs, contains(contains('operation=model_sign_in_copy')));
        expect(logs, contains(contains('event=ui.guarded_action.failed')));
        await controller.modelDelivery!.cancel();
      } else {
        await controller.cancel(confirmed: true);
        expect(controller.stage, SetupStage.cancelled);
        expect(fake.cancels, 1);
        expect(fixture.modelStore.keys, isEmpty);
        expect(logs, contains(contains('operation=model_oauth_cancel')));
      }
      await controller.settled;
      controller.retire();
      await tester.pump();
      expect(logs.join(), isNot(contains('TEST-CODE')));
    });
  }
}
