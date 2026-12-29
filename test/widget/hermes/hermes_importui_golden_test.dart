// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_models.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_history_import_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_history_offer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/importui_fixture.dart';
import 'hermes_importui_test.dart' show OfferPairingActions;

/// Captures production surfaces, then lays out their unmodified pixels. The
/// design board's specimen widgets are deliberately not part of these tests.
Future<ui.Image> _capture(
  WidgetTester tester, {
  required String language,
  required Brightness brightness,
  required String surface,
  required Size size,
  bool telegram = false,
}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  PlatformUI.debugIsDesktopOverride = size.width > 600 || size.width == 280;
  final key = GlobalKey();
  final offer = surface.startsWith('offer');
  var state = importuiState(
    surface == 'offer_checking'
        ? 'loading'
        : offer
        ? 'offer'
        : surface,
    language,
  );
  if (telegram) {
    state = HermesHistoryImportViewState(
      phase: state.phase,
      conversations: state.conversations,
      selected: state.conversations
          .where((c) => c.platform == 'telegram')
          .take(12)
          .map((c) => c.session)
          .toSet(),
    );
  }
  final controller = ImportuiFixtureController(state);
  final pairingFixture = E2eControllerFixture<PairingController, PairingState>(
    () => PairingController((ref) => OfferPairingActions()),
    overrides: [
      hermesHistoryImportControllerProvider(
        'fixture',
      ).overrideWith(() => controller),
    ],
  );
  final pairing = pairingFixture.notifier;
  await pairing.start('fixture', null);
  await pairing.confirm();
  final Widget home = offer
      ? PairingScreen(
          controllerProvider: pairingFixture.provider,
          historyOffer: const HermesHistoryOffer(gatewayId: 'fixture'),
        )
      : surface == 'list'
      ? _ListFixture(dense: size.width == 280, language: language)
      : const HermesHistoryImportScreen(gatewayId: 'fixture');
  await tester.pumpWidget(
    pairingFixture.scope(
      ProviderScope(
        overrides: const [],
        child: RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: Locale(language),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: TickerMode(enabled: false, child: child!),
            ),
            initialRoute: '/capture',
            routes: {
              '/': (_) => const SizedBox.shrink(),
              '/capture': (_) => home,
            },
          ),
        ),
      ),
    ),
  );
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
  if (telegram) {
    await tester.tap(
      find.byKey(const ValueKey('hermes-import-filter-telegram')),
    );
    await tester.pump();
  }
  expect(tester.takeException(), isNull);
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final shot = await tester.runAsync(() => boundary.toImage(pixelRatio: 1));
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  pairingFixture.container.dispose();
  return shot!;
}

Future<void> _compare(
  WidgetTester tester,
  String path,
  List<(ui.Image, Offset)> cells,
  Size size,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..drawColor(Colors.white, BlendMode.src);
  for (final cell in cells) {
    canvas.drawImage(cell.$1, cell.$2, Paint());
  }
  final picture = recorder.endRecording();
  final board = await tester.runAsync(
    () => picture.toImage(size.width.toInt(), size.height.toInt()),
  );
  await expectLater(board!, matchesGoldenFile(path));
  board.dispose();
  picture.dispose();
  for (final cell in cells) {
    cell.$1.dispose();
  }
}

class _ListFixture extends StatelessWidget {
  const _ListFixture({required this.dense, required this.language});
  final bool dense;
  final String language;
  @override
  Widget build(BuildContext context) {
    final rows = importuiConversations(language);
    return Scaffold(
      backgroundColor: dense ? context.chroma.chrome : context.chroma.canvas,
      body: SafeArea(
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(AppLocalizations.of(context)!.conversations),
            ),
            for (var i = 0; i < 7; i++)
              ConversationListItemRow(
                item: ConversationListItem(
                  localConversationId: i,
                  kind: ConversationKind.hermesRelay,
                  title:
                      rows[i].title ?? AppLocalizations.of(context)!.untitled,
                  engineLabel: 'Hermes',
                  activityAt: DateTime(2026, 10, 30 - i),
                  createdAt: DateTime(2026, 10, 30 - i),
                  preview: language == 'ru'
                      ? 'Готово, все изменения сохранены.'
                      : 'Done, all changes are saved.',
                  unread: i == 0,
                  archived: false,
                  availability: ConversationListAvailability.available,
                  origin: null,
                  pendingMutation: null,
                ),
                now: DateTime(2026, 10, 31),
                onTap: () {},
                onActions: () {},
                onDelete: () async {},
                dense: dense,
                leading: ConversationIconTile(raw: null, size: dense ? 32 : 40),
                importedSource: [2, 3, 4, 6].contains(i)
                    ? rows[i].platform
                    : null,
              ),
          ],
        ),
      ),
    );
  }
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });
  for (final language in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      final suffix = '${language}_${brightness.name}';
      testWidgets('approved pairing and selection $suffix', (tester) async {
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        Future<ui.Image> shot(
          String surface,
          Size size, {
          bool telegram = false,
        }) => _capture(
          tester,
          language: language,
          brightness: brightness,
          surface: surface,
          size: size,
          telegram: telegram,
        );
        await _compare(tester, 'goldens/importui_board_$suffix.png', [
          (await shot('offer', const Size(360, 900)), const Offset(0, 0)),
          (await shot('offer', const Size(1280, 900)), const Offset(376, 0)),
          (
            await shot('select', const Size(360, 1556), telegram: true),
            const Offset(0, 916),
          ),
          (
            await shot('select', const Size(1280, 1556)),
            const Offset(376, 916),
          ),
        ], const Size(1656, 2472));
      });
      testWidgets('approved phone states and list provenance $suffix', (
        tester,
      ) async {
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final cells = <(ui.Image, Offset)>[];
        final states = [
          'offer_checking',
          'running',
          'paused',
          'done',
          'all_done',
          'failed',
          'list',
          'list',
        ];
        for (var i = 0; i < states.length; i++) {
          cells.add((
            await _capture(
              tester,
              language: language,
              brightness: brightness,
              surface: states[i],
              size: Size(i == 7 ? 280 : 360, 900),
            ),
            Offset((i % 4) * 376, (i ~/ 4) * 916),
          ));
        }
        await _compare(
          tester,
          'goldens/importui_states_$suffix.png',
          cells,
          const Size(1488, 1816),
        );
      });
      testWidgets('approved desktop running and retry $suffix', (tester) async {
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await _compare(tester, 'goldens/importui_desktop_$suffix.png', [
          (
            await _capture(
              tester,
              language: language,
              brightness: brightness,
              surface: 'running',
              size: const Size(1280, 900),
            ),
            Offset.zero,
          ),
          (
            await _capture(
              tester,
              language: language,
              brightness: brightness,
              surface: 'done',
              size: const Size(1280, 900),
            ),
            const Offset(0, 916),
          ),
        ], const Size(1280, 1816));
      });
    }
  }
}
