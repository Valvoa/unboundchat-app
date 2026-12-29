// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_forms.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_access_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_picker.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_sign_in_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/shared/widgets/capability_tag.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';

import '../../helpers/design_golden_harness.dart';

// Design preview only: MODEL_CAPTURE=1 writes PNGs for owner review.
const _out = 'build/model-access-preview';

Future<void> _pump(
  WidgetTester tester,
  Widget Function(BuildContext context, AppLocalizations l) home, {
  Brightness brightness = Brightness.dark,
  double height = 1100,
}) async {
  PlatformUI.debugIsDesktopOverride = false;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  tester.view.physicalSize = Size(360, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ProviderScope(
      child: RepaintBoundary(
        key: const ValueKey('preview'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: AppTheme.fromSeed(AccentPresets.all[0].color, brightness),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: Builder(
            builder: (context) => home(context, AppLocalizations.of(context)!),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(seconds: 2));
}

Future<void> _capture(WidgetTester tester, String name) async {
  if (Platform.environment['MODEL_CAPTURE'] != '1') return;
  final boundary = tester.firstRenderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('preview')),
  );
  await tester.runAsync(() async {
    final picture = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await picture.toByteData(format: ui.ImageByteFormat.png);
      final file = File('$_out/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      picture.dispose();
    }
  });
}

Widget _byocPage(
  AppLocalizations l, {
  required int step,
  required String title,
  required List<Widget> children,
}) => SettingsScaffold(
  title: l.byocTitle,
  child: SingleChildScrollView(
    padding: const EdgeInsets.only(top: AppSpacing.l, bottom: AppSpacing.xl),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ByocStepHeader(step: step, title: title),
        ...children,
      ],
    ),
  ),
);

Widget _cta(String label, {VoidCallback? onPressed}) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
  child: CtaButton(label: label, onPressed: onPressed ?? () {}),
);

Widget _modelStep(AppLocalizations l, ModelAccessDraft draft) => _byocPage(
  l,
  step: 2,
  title: l.byocStepModel,
  children: [
    ModelAccessPicker(draft: draft, onGetKey: () {}),
    const SizedBox(height: AppSpacing.l),
    _cta(l.continueButton),
  ],
);

void main() {
  setUpAll(loadDesignGoldenFonts);

  testWidgets('byoc model step: app already has an OpenRouter key', (
    tester,
  ) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await _pump(tester, (_, l) => _modelStep(l, draft));
    expect(find.text('Use my OpenRouter key'), findsOneWidget);
    expect(find.byKey(const ValueKey('model-access-key')), findsNothing);
    await _capture(tester, 'byoc_model_saved');
  });

  testWidgets('byoc model step: no key yet', (tester) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: false);
    addTearDown(draft.dispose);
    await _pump(tester, (_, l) => _modelStep(l, draft));
    expect(find.byKey(const ValueKey('model-access-key')), findsOneWidget);
    await _capture(tester, 'byoc_model_nokey');
  });

  testWidgets('byoc model step: subscription', (tester) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true)
      ..kind = ModelAccessKind.subscription;
    addTearDown(draft.dispose);
    await _pump(tester, (_, l) => _modelStep(l, draft));
    await _capture(tester, 'byoc_model_subscription');
  });

  testWidgets('byoc model step: another provider key', (tester) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true)
      ..kind = ModelAccessKind.apiKey
      ..apiKeyProvider = ModelProviders.apiKeys[1];
    addTearDown(draft.dispose);
    await _pump(tester, (_, l) => _modelStep(l, draft));
    await _capture(tester, 'byoc_model_otherkey');
  });

  testWidgets('byoc create: device-code sign-in', (tester) async {
    await _pump(
      tester,
      (_, l) => _byocPage(
        l,
        step: 4,
        title: l.byocStepCreate,
        children: [
          const ByocProgressSteps(
            progress: SetupProgress.waiting,
            model: ByocModelProgress.connecting,
          ),
          const SizedBox(height: AppSpacing.m),
          ModelSignInCard(
            provider: 'ChatGPT',
            code: 'WXYZ-4821',
            expiresInMinutes: 14,
            onOpenPage: () {},
            onCopyCode: () {},
          ),
        ],
      ),
    );
    await _capture(tester, 'byoc_create_signin');
  });

  testWidgets('byoc create: paste-back sign-in', (tester) async {
    await _pump(
      tester,
      (_, l) => _byocPage(
        l,
        step: 4,
        title: l.byocStepCreate,
        children: [
          const ByocProgressSteps(
            progress: SetupProgress.waiting,
            model: ByocModelProgress.connecting,
          ),
          const SizedBox(height: AppSpacing.m),
          ModelSignInCard(
            provider: 'Claude',
            onOpenPage: () {},
            onSubmitCode: (_) {},
          ),
        ],
      ),
    );
    await _capture(tester, 'byoc_create_paste');
  });

  testWidgets('byoc create: model with a key, in progress', (tester) async {
    await _pump(
      tester,
      (_, l) => _byocPage(
        l,
        step: 4,
        title: l.byocStepCreate,
        children: const [
          ByocProgressSteps(
            progress: SetupProgress.booting,
            model: ByocModelProgress.pending,
          ),
        ],
      ),
    );
    await _capture(tester, 'byoc_create_key');
  });

  testWidgets('byoc done names the model', (tester) async {
    await _pump(
      tester,
      (_, l) => SettingsScaffold(
        title: l.byocTitle,
        child: ListView(
          padding: const EdgeInsets.only(top: AppSpacing.l),
          children: [
            StateCard(
              margin: const EdgeInsetsDirectional.fromSTEB(
                AppSpacing.l,
                0,
                AppSpacing.l,
                AppSpacing.l,
              ),
              icon: AppIcons.check,
              tone: StateCardTone.ok,
              title: l.byocDone,
              subtitle: l.byocDoneSubtitleModel('OpenRouter'),
            ),
            _cta(l.byocStartChatting),
          ],
        ),
      ),
      brightness: Brightness.light,
    );
    await _capture(tester, 'byoc_done_model');
  });

  for (final brightness in Brightness.values) {
    testWidgets('settings: AI model, ${brightness.name}', (tester) async {
      await _pump(
        tester,
        (_, _) => HermesModelAccessScreen(
          connected: const [
            ConnectedModelAccess(
              provider: ModelProviders.openRouter,
              subscription: false,
              model: 'anthropic/claude-sonnet-4.5',
              isDefault: true,
            ),
            ConnectedModelAccess(
              provider: ModelProvider('openai-codex', 'ChatGPT'),
              subscription: true,
              model: 'gpt-5.5',
            ),
          ],
          onAdd: () {},
          onMakeDefault: (_) {},
          onRemove: (_) {},
        ),
        brightness: brightness,
      );
      await _capture(tester, 'settings_model_${brightness.name}');
    });
  }

  testWidgets('settings: AI model, none connected', (tester) async {
    await _pump(
      tester,
      (_, _) => HermesModelAccessScreen(
        connected: const [],
        onAdd: () {},
        onMakeDefault: (_) {},
        onRemove: (_) {},
      ),
    );
    await _capture(tester, 'settings_model_empty');
  });

  testWidgets('settings: add model access', (tester) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await _pump(
      tester,
      (_, l) => SettingsScaffold(
        title: l.hermesModelAdd,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(
            top: AppSpacing.l,
            bottom: AppSpacing.xl,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ModelAccessPicker(draft: draft, onGetKey: () {}),
              const SizedBox(height: AppSpacing.l),
              _cta(l.hermesModelConnect),
            ],
          ),
        ),
      ),
    );
    await _capture(tester, 'settings_model_add');
  });

  for (final paid in [true, false]) {
    testWidgets('hermes settings: server-down alerts, paid=$paid', (
      tester,
    ) async {
      await _pump(
        tester,
        (_, l) => SettingsScaffold(
          title: l.hermes,
          child: ListView(
            padding: const EdgeInsets.only(top: AppSpacing.l),
            children: [
              SettingsCard(
                children: [
                  SettingsRow(
                    icon: AppIcons.lock,
                    title: l.hermesModeEncryptedChoiceTitle,
                    subtitle: l.hermesModeEncryptedChoiceBody,
                    subtitleMaxLines: null,
                    onTap: () {},
                  ),
                  SettingsRow(
                    icon: AppIcons.code,
                    title: l.hermesRichAnswersTitle,
                    onTap: () {},
                  ),
                  if (paid)
                    SettingsToggleRow(
                      icon: AppIcons.notifications,
                      title: l.serverAlertSettingTitle,
                      subtitle: l.serverAlertSettingSubtitle,
                      value: true,
                      onChanged: (_) {},
                    )
                  else
                    SettingsRow(
                      icon: AppIcons.notifications,
                      title: l.serverAlertSettingTitle,
                      subtitle: l.serverAlertSettingSubtitle,
                      trailing: CapabilityTag(
                        label: l.planColumnPro.toUpperCase(),
                        variant: CapabilityTagVariant.accent,
                      ),
                      onTap: () {},
                    ),
                ],
              ),
            ],
          ),
        ),
        height: 420,
      );
      await _capture(tester, 'alerts_${paid ? 'paid' : 'free'}');
    });
  }
}
