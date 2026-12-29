// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/widgets/section_header.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_command_block.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/note.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import '../../helpers/design_golden_harness.dart';

final designManualPairingCommand =
    "curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --version ${ByocReleasePins.current!.connectorVersion} --user --pair 'ub1.7Q2MKX9VJ4R8TZ3NWB6PDH5LC'";

Widget manualPairingDesign(
  AppLocalizations l,
  BuildContext context,
  String state,
) {
  final c = context.chroma;
  return SettingsScaffold(
    title: l.e2ePairingTitle,
    child: ListView(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
      children: [
        if (state == 'paired')
          StateCard(
            margin: const EdgeInsetsDirectional.fromSTEB(
              AppSpacing.l,
              0,
              AppSpacing.l,
              AppSpacing.l,
            ),
            icon: AppIcons.check,
            tone: StateCardTone.ok,
            title: l.e2ePairingSuccess,
            subtitle: l.byocDoneSubtitle,
          ),
        if (state == 'paired')
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: CtaButton(label: l.byocStartChatting, onPressed: () {}),
          )
        else ...[
          const OpenRailNote(
            'Run this on your server. It installs Unbound Connector and pairs it with this phone.',
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: HermesCommandBlock(
              label: 'Unbound Connector',
              command: designManualPairingCommand,
              copyLabel: l.copy,
              onCopy: () {},
              horizontalScroll: true,
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          if (state == 'waiting' || state == 'revealed')
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: Row(
                children: [
                  const PixelHopIndicator(scale: .6),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      'Waiting for your server…',
                      style: AppTypography.supporting.copyWith(
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                  Text(
                    'Works for 10 min',
                    style: AppTypography.note.copyWith(color: c.textTertiary),
                  ),
                ],
              ),
            ),
          if (state == 'expired') ...[
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AppCallout(
                tone: CalloutTone.warning,
                icon: AppIcons.timer,
                message: 'This command expired.',
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: CtaButton(
                label: 'Get a new command',
                icon: AppIcons.refresh,
                onPressed: () {},
              ),
            ),
          ],
          if (state != 'revealed') ...[
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: Text(
                l.e2eManualPairNeedsAgent,
                style: AppTypography.supporting.copyWith(
                  color: c.textSecondary,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, AppLayout.hitTarget),
                    visualDensity: VisualDensity.standard,
                    foregroundColor: c.accentInk,
                  ),
                  onPressed: () {},
                  icon: const Icon(AppIcons.openInNew, size: 16),
                  label: Text(l.e2eManualPairGuide),
                ),
              ),
            ),
          ],
          if (state == 'revealed') ...[
            SectionHeader(label: l.e2eManualPairSelfHostedHeader),
            SettingsCard(
              dividers: false,
              children: [
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.l),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        minLines: 3,
                        maxLines: 6,
                        decoration: InputDecoration(
                          labelText: l.e2ePairingPaste,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.l),
                      CtaButton(
                        label: l.continueButton,
                        variant: CtaVariant.secondary,
                        onPressed: () {},
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ] else
            _alreadyInstalled(l, context),
        ],
      ],
    ),
  );
}

Widget _alreadyInstalled(AppLocalizations l, BuildContext context) {
  final c = context.chroma;
  return Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(
      AppSpacing.l,
      AppSpacing.m,
      AppSpacing.l,
      0,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l.e2eManualPairAlreadyInstalled,
          style: AppTypography.supporting.copyWith(color: c.textSecondary),
        ),
        Semantics(
          container: true,
          button: true,
          label: l.e2eManualPairSelfHostedLink,
          excludeSemantics: true,
          child: TextButton(
            style: TextButton.styleFrom(
              padding: EdgeInsets.zero,
              minimumSize: const Size(0, AppLayout.hitTarget),
              visualDensity: VisualDensity.standard,
              alignment: AlignmentDirectional.centerStart,
              foregroundColor: c.accentInk,
            ),
            onPressed: () {},
            child: Text(
              l.e2eManualPairSelfHostedLink,
              style: AppTypography.supporting.copyWith(
                color: c.accentInk,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    for (final state in ['waiting', 'revealed', 'expired', 'paired']) {
      testWidgets('manual pairing $state ${brightness.name}', (tester) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = const Size(360, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          ProviderScope(
            child: RepaintBoundary(
              key: const ValueKey('preview'),
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: AppTheme.fromSeed(
                  AccentPresets.all[0].color,
                  brightness,
                ),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(disableAnimations: true),
                  child: child!,
                ),
                home: Builder(
                  builder: (context) => manualPairingDesign(
                    AppLocalizations.of(context)!,
                    context,
                    state,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 2));
        final boundary = tester.firstRenderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('preview')),
        );
        await tester.runAsync(() async {
          final img = await boundary.toImage(pixelRatio: 1);
          final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
          final f = File(
            'build/manual-pairing-preview/${state}_${brightness.name}.png',
          );
          await f.parent.create(recursive: true);
          await f.writeAsBytes(bytes!.buffer.asUint8List());
          img.dispose();
        });
      });
    }
  }
}
