// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/widgets/section_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_status_pulse.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_management_dialogs.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/circular_icon_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/e2e/presentation/legacy_connection_removal_offer.dart';
import 'manual_pairing_test_support.dart';
import 'migration_removal_test_support.dart';

// Approved Opus specimens, with the owner-requested below-status phone action.
// Each live screen must match its independent design composition pixel for pixel.
// Existing screen structure is copied only where the proposed insert needs it.
class _Copy {
  const _Copy(this.ru);
  final bool ru;

  String get title => ru
      ? 'Удалить старое незашифрованное подключение?'
      : 'Remove the old unencrypted connection?';
  String get body => ru
      ? 'Ваши другие устройства всё ещё видят этот сервер через старое '
            'подключение. Оно не зашифровано сквозным шифрованием. Удалите '
            'его, чтобы все устройства пользовались зашифрованным.'
      : 'Your other devices still see this server through the old connection. '
            'It is not end-to-end encrypted. Remove it so every device uses '
            'the encrypted one.';
  String get removeOld =>
      ru ? 'Удалить старое подключение' : 'Remove old connection';
  String get keep => ru ? 'Оставить пока' : 'Keep for now';
  String get note => ru
      ? 'Зашифрованное подключение принадлежит одному устройству. Чтобы '
            'пользоваться этим сервером на другом устройстве, откройте '
            '«Устройства» → «Добавить устройство».'
      : 'Encrypted connections belong to one device. To use this server on '
            'another device, open Devices → Add a device.';
  String get replaced => ru
      ? 'Заменено зашифрованным подключением'
      : 'Replaced by an encrypted connection';
  String get remove => ru ? 'Удалить' : 'Remove';
  String get server => ru ? 'Домашний сервер' : 'Home server';
}

void _noop() {}

void _confirmRemoval(BuildContext context) {
  // Reuse the actual confirmation, but deliberately never execute its result.
  showHermesRevokeGatewayConfirmation(context);
}

class _PairingSuccess extends StatelessWidget {
  const _PairingSuccess(this.copy);
  final _Copy copy;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l.e2ePairingTitle,
      leading: const BackButton(onPressed: _noop),
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
        children: [
          StateCard(
            margin: const EdgeInsets.fromLTRB(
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
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: CtaButton(label: l.byocStartChatting, onPressed: _noop),
          ),
          const SizedBox(height: AppSpacing.l),
          SettingsCard(
            children: [
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      copy.title,
                      style: AppTypography.sectionTitle.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.s),
                    Text(
                      copy.body,
                      style: AppTypography.controlValue.copyWith(
                        color: context.chroma.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.l),
                    CtaButton(
                      label: copy.removeOld,
                      onPressed: () => _confirmRemoval(context),
                    ),
                    const SizedBox(height: AppSpacing.s),
                    CtaButton(
                      label: copy.keep,
                      variant: CtaVariant.secondary,
                      onPressed: _noop,
                    ),
                  ],
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Text(
              copy.note,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ManagementList extends StatelessWidget {
  const _ManagementList(this.copy, {this.live = false});
  final bool live;
  final _Copy copy;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l.hermesAgents,
      leading: const BackButton(onPressed: _noop),
      actions: [
        CircularIconButton(
          icon: AppIcons.refresh,
          tooltip: l.hermesRefreshAgents,
          onPressed: _noop,
        ),
        const SizedBox(width: AppSpacing.xs),
      ],
      // A scrolled list specimen: enrollment and account controls are above it.
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
        children: [
          SettingsCard(
            children: [
              SettingsRow(
                icon: AppIcons.lock,
                title: l.hermesModeEncryptedChoiceTitle,
                subtitle: l.hermesModeEncryptedChoiceBody,
                subtitleMaxLines: null,
                onTap: _noop,
              ),
              SettingsRow(
                icon: AppIcons.code,
                title: l.hermesRichAnswersTitle,
                onTap: _noop,
              ),
            ],
          ),
          SectionHeader(label: copy.server),
          SettingsCard(
            children: [
              HermesGatewayHead(
                gatewayId: 'proposal-encrypted',
                label: copy.server,
                connected: true,
                statusLabel: l.connected,
                freshness: HermesTopologyFreshness.none,
                checking: false,
                canRevoke: true,
                showActions: false,
              ),
              SettingsRow(
                icon: AppIcons.devices,
                title: l.devices,
                subtitle: l.e2eEncrypted,
                onTap: _noop,
              ),
              SettingsRow(
                icon: AppIcons.history,
                title: l.hermesImportRowTitle,
                subtitle: l.hermesImportRowSubtitle,
                onTap: _noop,
              ),
            ],
          ),
          SectionHeader(label: copy.server),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: OpenCornerBox(
              background: context.chroma.surface,
              child: live
                  ? HermesGatewayHead(
                      gatewayId: migrationSource,
                      label: copy.server,
                      connected: false,
                      freshness: HermesTopologyFreshness.none,
                      checking: false,
                      canRevoke: true,
                      replaced: true,
                      onRevokeGateway: () => _confirmRemoval(context),
                    )
                  : _ReplacedGatewayHead(copy),
            ),
          ),
        ],
      ),
    );
  }
}

// HermesGatewayHead's existing padding, avatar, typography and status row;
// only the specified warning and trailing Remove are added for this specimen.
class _ReplacedGatewayHead extends StatelessWidget {
  const _ReplacedGatewayHead(this.copy);
  final _Copy copy;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final remove = TextButton(
      onPressed: () => _confirmRemoval(context),
      style: TextButton.styleFrom(
        minimumSize: const Size(AppLayout.hitTarget, AppLayout.hitTarget),
        padding: PlatformUI.isDesktop ? null : EdgeInsets.zero,
        alignment: AlignmentDirectional.centerStart,
        visualDensity: PlatformUI.isDesktop ? null : VisualDensity.standard,
      ),
      child: Text(copy.remove),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.m,
        AppSpacing.s,
        AppSpacing.m,
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: context.chroma.pSelf.withValues(alpha: .18),
              borderRadius: BorderRadius.circular(AppRadius.button),
            ),
            child: Text(
              'H',
              style: AppTypography.keyMono.copyWith(
                color: context.chroma.pSelf,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  copy.server,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.controlLabel.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  copy.replaced,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.warning,
                  ),
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    const HermesStatusPulse(pulsing: false, connected: false),
                    const SizedBox(width: AppSpacing.xs),
                    Flexible(
                      child: Text(
                        'Hermes · ${l.hermesConnectionAtRefresh(l.notConnected)}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                    ),
                  ],
                ),
                if (!PlatformUI.isDesktop) remove,
              ],
            ),
          ),
          if (PlatformUI.isDesktop) remove,
          PopupMenuButton<String>(
            tooltip: l.options,
            onSelected: (action) {
              if (action == 'revoke') _confirmRemoval(context);
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'rename', child: Text(l.rename)),
              PopupMenuItem(value: 'revoke', child: Text(l.agentRemoveTitle)),
            ],
          ),
        ],
      ),
    );
  }
}

Future<ui.Image> _capture(
  WidgetTester tester, {
  required Widget screen,
  required double width,
  required Brightness brightness,
  required Locale locale,
}) async {
  PlatformUI.debugIsDesktopOverride = width == 1280;
  AppLayoutClass.debugOverride = width == 1280
      ? AppLayoutClass.desktop
      : AppLayoutClass.phone;
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  await tester.pumpWidget(const SizedBox.shrink());
  final boundaryKey = GlobalKey();
  await tester.pumpWidget(
    ProviderScope(
      overrides: migrationManagementOverrides(MigrationRemote()),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: RepaintBoundary(key: boundaryKey, child: child),
        ),
        onGenerateRoute: (_) => MaterialPageRoute(builder: (_) => screen),
        onGenerateInitialRoutes: (_) => [
          MaterialPageRoute(builder: (_) => const SizedBox()),
          MaterialPageRoute(builder: (_) => screen),
        ],
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  expect(find.byType(SettingsScaffold), findsOneWidget);
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  return (await tester.runAsync(() => boundary.toImage()))!;
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
  });
  for (final language in ['en', 'ru']) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('amrug owner board $language ${brightness.name}', (
        tester,
      ) async {
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          PlatformUI.debugIsDesktopOverride = null;
          AppLayoutClass.debugOverride = null;
        });
        final copy = _Copy(language == 'ru');
        final theme = AppTheme.fromSeed(AccentPresets.defaultSeed, brightness);
        final chroma = theme.extension<AppChroma>()!;
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder);
        const boardSize = Size(1688, 1928);
        canvas.drawColor(chroma.canvas, BlendMode.src);
        final captures = <ui.Image>[];
        for (var row = 0; row < 2; row++) {
          for (final width in [360.0, 1280.0]) {
            final image = await _capture(
              tester,
              screen: row == 0 ? _PairingSuccess(copy) : _ManagementList(copy),
              width: width,
              brightness: brightness,
              locale: Locale(language),
            );
            final qrFixture =
                E2eControllerFixture<PairingController, PairingState>(
                  () => PairingController((ref) => PasteActions()),
                  overrides: migrationManagementOverrides(MigrationRemote()),
                );
            final qr = qrFixture.notifier;
            await qr.start('fixture', null);
            await qr.confirm();
            final live = await _capture(
              tester,
              screen: row == 0
                  ? qrFixture.scope(
                      PairingScreen(
                        controllerProvider: qrFixture.provider,
                        onPaired: _noop,
                        migrationOffer: const LegacyConnectionRemovalOffer(
                          gatewayId: migrationSource,
                        ),
                      ),
                    )
                  : _ManagementList(copy, live: true),
              width: width,
              brightness: brightness,
              locale: Locale(language),
            );
            captures.add(live);
            await expectLater(live, matchesReferenceImage(image));
            captures.add(image);

            final x = width == 360 ? AppSpacing.l : 392.0;
            final y = AppSpacing.l + row * 952;
            canvas.drawImage(image, Offset(x, y + AppSpacing.xxl), Paint());

            // These are visual fixtures, but both removal entry points must
            // still lead to the shipped confirmation, with its data-loss copy.
            final remove = find.text(row == 0 ? copy.removeOld : copy.remove);
            expect(remove, findsOneWidget);
            await tester.tap(remove);
            await tester.pumpAndSettle();
            final l = await AppLocalizations.delegate.load(Locale(language));
            expect(find.text(l.agentRemoveConfirmTitle), findsOneWidget);
            expect(
              find.text(l.agentRemoveSimpleBody(l.hermesAgent)),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        final picture = recorder.endRecording();
        final board = (await tester.runAsync(
          () => picture.toImage(
            boardSize.width.toInt(),
            boardSize.height.toInt(),
          ),
        ))!;
        picture.dispose();
        tester.view.physicalSize = boardSize;
        await tester.pumpWidget(RawImage(image: board));
        await tester.pump();
        await expectLater(
          find.byType(RawImage),
          matchesGoldenFile(
            'goldens/amrug_board_${language}_${brightness.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        board.dispose();
        for (final capture in captures) {
          capture.dispose();
        }
      });
    }
  }
}
