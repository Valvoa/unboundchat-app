// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_add_page.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_picker.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/model_access_fake.dart';

final _catalog = [
  for (final id in ['openrouter', 'anthropic', 'openai-codex'])
    AgentCredentialProvider.fromJson({
      'provider': id,
      'auth_types': [id == 'openai-codex' ? 'oauth' : 'api_key'],
      'remote_oauth': id == 'openai-codex',
      'oauth_unavailable_code': null,
    }),
];
const _retryKey = ValueKey('hermes-model-discovery-retry');
final _retry = find.byKey(_retryKey);

Future<void> _pump(
  WidgetTester tester,
  List<Override> overrides, {
  Brightness brightness = Brightness.dark,
  DesignGoldenFormFactor form = DesignGoldenFormFactor.mobile,
  HermesAgentCredentialsClient? client,
}) async {
  prepareDesignGoldenViewport(tester, form);
  await pumpDesignGolden(
    tester,
    retry: (_, _) => null,
    tickerModeEnabled: true,
    home: const RepaintBoundary(
      key: ValueKey('add-retry-capture'),
      child: HermesModelAddPage(gatewayId: 'gw-test'),
    ),
    brightness: brightness,
    formFactor: form,
    overrides: [
      agentCredentialsClientProvider(
        'gw-test',
      ).overrideWithValue(client ?? FakeModelCredentials().client),
      selectedModelProvider.overrideWithValue(setupCatalogModel),
      ...overrides,
    ],
  );
  await tester.pumpAndSettle();
}

// Optional before/after evidence for the approved failure-state action.
Future<void> _capture(WidgetTester tester, String name) async {
  final stage = Platform.environment['MODEL_ADD_CAPTURE'];
  if (stage != 'before' && stage != 'after') return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('add-retry-capture')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('build/fx-herm3-evidence/$stage-$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      testWidgets('catalog retry ${brightness.name} ${form.name}', (
        tester,
      ) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var reads = 0;
        var savedReads = 0;
        final gate = Completer<List<AgentCredentialProvider>>();
        await _pump(
          tester,
          [
            agentCredentialsProvidersProvider('gw-test').overrideWith((
              _,
            ) async {
              if (++reads <= 2) {
                throw const AgentCredentialsException(
                  AgentCredentialsFailure.timedOut,
                );
              }
              return gate.future;
            }),
            hasSavedAgentOpenRouterKeyProvider.overrideWith((_) async {
              savedReads++;
              return true;
            }),
          ],
          brightness: brightness,
          form: form,
        );
        await _capture(tester, '${brightness.name}-${form.name}');
        final l = AppLocalizations.of(
          tester.element(find.byType(HermesModelAddPage)),
        )!;
        expect(_retry, findsOneWidget);
        expect(find.text(l.retry), findsOneWidget);
        expect(tester.getSize(_retry).height, 44);
        expect(
          tester.widget<AppDialogButton>(_retry).variant,
          AppDialogButtonVariant.ghost,
        );
        final retryRect = tester.getRect(_retry);
        final calloutRect = tester.getRect(find.byType(AppCallout).first);
        final introRect = tester.getRect(find.text(l.modelAccessIntro));
        expect(retryRect.width, lessThan(calloutRect.width));
        expect(retryRect.left, calloutRect.left);
        expect(retryRect.top - calloutRect.bottom, AppSpacing.m);
        expect(introRect.top - retryRect.bottom, AppSpacing.m);
        final semantics = tester.ensureSemantics();
        expect(
          tester.getSemantics(_retry),
          matchesSemantics(
            isButton: true,
            hasEnabledState: true,
            isEnabled: true,
            isFocusable: true,
            hasTapAction: true,
            hasFocusAction: true,
            label: l.retry,
          ),
        );
        semantics.dispose();
        expect(
          tester
              .widget<ModelAccessPicker>(find.byType(ModelAccessPicker))
              .enabled,
          isFalse,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.agent_credentials.timed_out'),
              contains('operation=model_access_add_load'),
              contains('errorCode=provider_timeout'),
            ),
          ),
        );
        await tester.tap(_retry);
        await tester.pumpAndSettle();
        expect(reads, 2);
        expect(_retry, findsOneWidget);
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.agent_credentials.timed_out'),
              contains('operation=model_access_add_retry'),
              contains('errorRuntimeType=ApplicationError'),
              contains('errorCode=provider_timeout'),
              contains('requestId='),
              contains('durationMs='),
            ),
          ),
        );
        await tester.tap(_retry);
        await tester.pump();
        expect(tester.widget<AppDialogButton>(_retry).onPressed, isNull);
        await tester.tap(_retry);
        await tester.pump();
        expect(reads, 3);
        gate.complete(_catalog);
        await tester.pumpAndSettle();
        expect(_retry, findsNothing);
        expect(savedReads, 1);
        expect(
          tester
              .widget<ModelAccessPicker>(find.byType(ModelAccessPicker))
              .enabled,
          isTrue,
        );
        expect(
          tester
              .widget<CtaButton>(
                find.byKey(const ValueKey('hermes-model-connect')),
              )
              .onPressed,
          isNotNull,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.agent_credentials.started'),
              contains('operation=model_access_add_retry'),
              contains('requestId='),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.agent_credentials.ok'),
              contains('operation=model_access_add_retry'),
              contains('durationMs='),
              contains('requestId='),
            ),
          ),
        );
      });
    }
  }

  for (final catalogAlsoFails in [false, true]) {
    testWidgets('saved-key retry; catalog failure=$catalogAlsoFails', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var catalogReads = 0;
      var savedReads = 0;
      var fail = true;
      await _pump(tester, [
        agentCredentialsProvidersProvider('gw-test').overrideWith((_) async {
          catalogReads++;
          if (fail && catalogAlsoFails) throw StateError('synthetic catalog');
          return _catalog;
        }),
        hasSavedAgentOpenRouterKeyProvider.overrideWith((_) async {
          savedReads++;
          if (fail) throw StateError('synthetic storage');
          return true;
        }),
      ]);
      expect(_retry, findsOneWidget);
      await tester.tap(_retry);
      await tester.pumpAndSettle();
      expect(_retry, findsOneWidget);
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.agent_credentials.failed'),
            contains('operation=model_access_add_retry'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=provider_authentication_failed'),
            contains('durationMs='),
          ),
        ),
      );
      fail = false;
      await tester.tap(_retry);
      await tester.pumpAndSettle();
      expect(savedReads, 3);
      expect(catalogReads, catalogAlsoFails ? 3 : 1);
      expect(_retry, findsNothing);
      final picker = tester.widget<ModelAccessPicker>(
        find.byType(ModelAccessPicker),
      );
      expect(picker.enabled, isTrue);
      expect(picker.draft.hasSavedOpenRouterKey, isTrue);
    });
  }

  testWidgets('retry retains unsent provider, model and key', (tester) async {
    var fail = false;
    await _pump(tester, [
      agentCredentialsProvidersProvider('gw-test').overrideWith((_) async {
        if (fail) throw StateError('synthetic discovery');
        return _catalog;
      }),
      hasSavedAgentOpenRouterKeyProvider.overrideWith((_) async {
        if (fail) throw StateError('synthetic storage');
        return true;
      }),
    ]);
    await tester.tap(find.byKey(const ValueKey('model-access-apiKey')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('model-access-key')),
      'private-unsent-canary',
    );
    await tester.pump();
    final draft = tester
        .widget<ModelAccessPicker>(find.byType(ModelAccessPicker))
        .draft;
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesModelAddPage)),
    );
    fail = true;
    container.invalidate(agentCredentialsProvidersProvider('gw-test'));
    container.invalidate(hasSavedAgentOpenRouterKeyProvider);
    await tester.pumpAndSettle();
    expect(_retry, findsOneWidget);
    fail = false;
    await tester.tap(_retry);
    await tester.pumpAndSettle();
    final restored = tester
        .widget<ModelAccessPicker>(find.byType(ModelAccessPicker))
        .draft;
    expect(restored, same(draft));
    expect(restored.kind, ModelAccessKind.apiKey);
    expect(restored.provider.id, 'anthropic');
    expect(restored.model, setupCatalogModel);
    expect(restored.key.text, 'private-unsent-canary');
  });

  testWidgets('retry preserves refusal copy and rechecks administrator', (
    tester,
  ) async {
    var administratorChecks = 0;
    final fake = FakeModelCredentials();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final client = HermesAgentCredentialsClient(
      request: fake.request,
      readOpenRouterKey: () async => null,
      requireCurrent: () {},
      encryptedConnectorAvailable: () => true,
      isAdministrator: () async {
        administratorChecks++;
        return false;
      },
    );
    await _pump(tester, [
      hasSavedAgentOpenRouterKeyProvider.overrideWith((_) async => true),
    ], client: client);
    final l = AppLocalizations.of(
      tester.element(find.byType(HermesModelAddPage)),
    )!;
    expect(find.text(l.modelAccessNotAllowed), findsOneWidget);
    expect(find.text(l.modelAccessUnreachable), findsNothing);
    await tester.tap(_retry);
    await tester.pumpAndSettle();
    expect(administratorChecks, 2);
    expect(fake.calls, isEmpty);
    expect(find.text(l.modelAccessNotAllowed), findsOneWidget);
    for (final operation in [
      'model_access_add_load',
      'model_access_add_retry',
    ]) {
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.agent_credentials.blocked'),
            contains('operation=$operation'),
            contains('errorCode=agent_credentials_unauthorized_device'),
          ),
        ),
      );
    }
    expect(logs.join(), isNot(contains('event=api.agent_credentials.failed')));
  });

  testWidgets('setup policy still hides retry and discovery', (tester) async {
    var reads = 0;
    await _pump(tester, [
      agentSetupOfferedProvider.overrideWithValue(false),
      agentCredentialsProvidersProvider('gw-test').overrideWith((_) async {
        reads++;
        return _catalog;
      }),
    ]);
    expect(reads, 0);
    expect(_retry, findsNothing);
    expect(find.byType(ModelAccessPicker), findsNothing);
  });
}
