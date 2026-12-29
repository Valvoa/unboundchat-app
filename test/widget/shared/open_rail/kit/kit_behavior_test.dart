// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/big_code.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/empty_state.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/kbd_badge.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/kicker.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/password_strength_meter.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_segmented.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pixel_meter.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/shake.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/swipe_row.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

Future<void> pumpKit(
  WidgetTester tester,
  Widget child, {
  TextDirection direction = TextDirection.ltr,
  bool reduce = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
          child: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: Center(child: SizedBox(width: 320, child: child)),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('CTA runs once while async work is busy', (tester) async {
    var calls = 0;
    final done = Completer<void>();
    await pumpKit(
      tester,
      CtaButton(
        label: 'Connect',
        busyLabel: 'Connecting',
        onPressedAsync: () async {
          calls++;
          await done.future;
        },
      ),
    );
    await tester.tap(find.text('Connect'));
    await tester.pump();
    expect(find.text('Connecting'), findsOneWidget);
    await tester.tap(find.text('Connecting'));
    expect(calls, 1);
    done.complete();
    await tester.pump();
    expect(find.text('Connect'), findsOneWidget);
  });

  testWidgets('key field hides and shows a key and keeps an RTL key LTR', (
    tester,
  ) async {
    final controller = TextEditingController(text: 'sk-test');
    addTearDown(controller.dispose);
    await pumpKit(
      tester,
      KeyField(controller: controller, label: 'API key'),
      direction: TextDirection.rtl,
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).textDirection,
      TextDirection.ltr,
    );
    await tester.tap(find.byIcon(AppIcons.visibilityOutlined));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isFalse,
    );
  });

  testWidgets('key field keeps themed input borders hidden at rest and focus', (
    tester,
  ) async {
    final controller = TextEditingController(text: 'sk-test');
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await pumpKit(tester, KeyField(controller: controller, focusNode: focus));

    InputDecoration decoration() =>
        tester.widget<InputDecorator>(find.byType(InputDecorator)).decoration;

    expect(decoration().filled, isFalse);
    expect(decoration().border, InputBorder.none);
    expect(decoration().enabledBorder, InputBorder.none);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    expect(decoration().filled, isFalse);
    expect(decoration().focusedBorder, InputBorder.none);
    expect(decoration().errorBorder, InputBorder.none);
    expect(decoration().focusedErrorBorder, InputBorder.none);
    expect(decoration().disabledBorder, InputBorder.none);
  });

  testWidgets('shake moves and settles, while reduced motion stays still', (
    tester,
  ) async {
    final controller = ShakeController();
    addTearDown(controller.dispose);
    Widget scene() =>
        ShakeTransition(controller: controller, child: const Text('Error'));
    await pumpKit(tester, scene(), reduce: false);
    controller.shake();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      tester
          .widget<Transform>(
            find
                .ancestor(
                  of: find.text('Error'),
                  matching: find.byType(Transform),
                )
                .first,
          )
          .transform
          .getTranslation()
          .x,
      isNot(0),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      tester
          .widget<Transform>(
            find
                .ancestor(
                  of: find.text('Error'),
                  matching: find.byType(Transform),
                )
                .first,
          )
          .transform
          .getTranslation()
          .x,
      0,
    );
    await pumpKit(tester, scene());
    controller.shake();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      tester
          .widget<Transform>(
            find
                .ancestor(
                  of: find.text('Error'),
                  matching: find.byType(Transform),
                )
                .first,
          )
          .transform
          .getTranslation()
          .x,
      0,
    );
  });

  testWidgets('password meter clamps its value', (tester) async {
    await pumpKit(tester, const PasswordStrengthMeter(criteriaMet: 9));
    expect(
      tester.getSemantics(find.byType(PasswordStrengthMeter)).value,
      '4 / 4',
    );
  });

  testWidgets('big code spells characters in semantics and stays LTR in RTL', (
    tester,
  ) async {
    await pumpKit(
      tester,
      const BigCode(code: 'A1-B'),
      direction: TextDirection.rtl,
    );
    expect(find.bySemanticsLabel('A 1 - B'), findsOneWidget);
    expect(
      tester
          .widget<Directionality>(
            find
                .ancestor(
                  of: find.text('A'),
                  matching: find.byType(Directionality),
                )
                .first,
          )
          .textDirection,
      TextDirection.ltr,
    );
  });

  testWidgets('state card uses the open corner', (tester) async {
    await pumpKit(
      tester,
      const StateCard(
        icon: Icons.check,
        tone: StateCardTone.ok,
        title: 'Connected',
      ),
    );
    expect(find.byType(OpenCornerBox), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
  });

  testWidgets('option card reports selection and activates', (tester) async {
    var count = 0;
    await pumpKit(
      tester,
      OptionCard(
        icon: Icons.shield,
        title: 'Semi',
        selected: true,
        onTap: () => count++,
      ),
    );
    expect(
      tester.getSemantics(find.byType(OptionCard)).flagsCollection.isSelected,
      Tristate.isTrue,
    );
    await tester.tap(find.text('Semi'));
    expect(count, 1);
  });

  testWidgets('radio card selects a new value', (tester) async {
    var chosen = 0;
    var calls = 0;
    await pumpKit(
      tester,
      RadioCard(
        value: 1,
        groupValue: 0,
        title: 'English',
        onChanged: (v) {
          chosen = v;
          calls++;
        },
      ),
    );
    await tester.tap(find.text('English'));
    expect(chosen, 1);
    expect(calls, 1);
  });

  testWidgets('segmented choice changes once', (tester) async {
    var chosen = 0;
    var calls = 0;
    await pumpKit(
      tester,
      PillSegmented(
        segments: const [
          PillSegment(value: 0, label: 'Day'),
          PillSegment(value: 1, label: 'Year'),
        ],
        value: 0,
        onChanged: (v) {
          chosen = v;
          calls++;
        },
      ),
    );
    await tester.tap(find.text('Year'));
    expect(chosen, 1);
    expect(calls, 1);
  });

  testWidgets('pill chip exposes on state and activates', (tester) async {
    var count = 0;
    await pumpKit(
      tester,
      PillChip(label: 'Favorite', on: true, onTap: () => count++),
    );
    expect(
      tester.getSemantics(find.byType(PillChip)).flagsCollection.isSelected,
      Tristate.isTrue,
    );
    await tester.tap(find.text('Favorite'));
    expect(count, 1);
  });

  testWidgets('keyboard badge keeps its shortcut text', (tester) async {
    await pumpKit(tester, const KbdBadge('Ctrl K'));
    expect(find.text('Ctrl K'), findsOneWidget);
    final badge = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byType(KbdBadge),
        matching: find.byType(DecoratedBox),
      ),
    );
    expect(
      (badge.decoration as BoxDecoration).border!.top.color,
      tester.element(find.byType(KbdBadge)).chroma.borderSubtle,
    );
    expect(
      tester.widget<Text>(find.text('Ctrl K')).style!.fontFamily,
      AppTypography.tagMono.fontFamily,
    );
  });

  testWidgets('kicker uppercases its caption', (tester) async {
    await pumpKit(tester, const Kicker('step one'));
    expect(find.text('STEP ONE'), findsOneWidget);
    final pixel = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byType(Kicker),
        matching: find.byType(DecoratedBox),
      ),
    );
    expect(
      (pixel.decoration as BoxDecoration).color,
      tester.element(find.byType(Kicker)).chroma.accent,
    );
  });

  testWidgets('swipe actions use logical edges in RTL', (tester) async {
    var start = 0;
    var end = 0;
    await pumpKit(
      tester,
      SwipeRow(
        startAction: SwipeAction(
          icon: Icons.delete,
          label: 'Delete',
          tone: Colors.red,
          toneContainer: Colors.redAccent,
          onTriggered: () => start++,
        ),
        endAction: SwipeAction(
          icon: Icons.star,
          label: 'Favorite',
          tone: Colors.amber,
          toneContainer: Colors.amberAccent,
          onTriggered: () => end++,
        ),
        child: const SizedBox(
          height: 70,
          child: ColoredBox(
            color: Colors.white,
            child: Center(child: Text('Row')),
          ),
        ),
      ),
      direction: TextDirection.rtl,
    );
    await tester.drag(find.text('Row'), const Offset(-110, 0));
    await tester.pump();
    expect(end, 1);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.drag(find.text('Row'), const Offset(110, 0));
    await tester.pump();
    expect(start, 1);
  });

  testWidgets('stagger is visible at once with reduced motion', (tester) async {
    FirstViewOnce.clearForTesting();
    expect(FirstViewOnce('list').claim(), isTrue);
    expect(FirstViewOnce('list').claim(), isFalse);
    await pumpKit(
      tester,
      const StaggeredReveal(index: 24, child: Text('Last')),
    );
    expect(find.text('Last'), findsOneWidget);
    expect(
      tester
          .widget<Opacity>(
            find
                .ancestor(of: find.text('Last'), matching: find.byType(Opacity))
                .first,
          )
          .opacity,
      1,
    );
  });

  testWidgets('composer frame makes a full-width hot open corner', (
    tester,
  ) async {
    await pumpKit(
      tester,
      const ComposerCardFrame(focused: true, child: Text('Message')),
    );
    expect(
      tester.widget<OpenCornerBox>(find.byType(OpenCornerBox)).hot,
      isTrue,
    );
    expect(tester.getSize(find.byType(OpenCornerBox)).width, 320);
  });

  testWidgets('empty state shows a title and the real logo', (tester) async {
    await pumpKit(tester, const OpenRailEmptyState(title: 'Empty'));
    expect(find.text('Empty'), findsOneWidget);
    expect(
      tester.widget<AnimatedUbLogo>(find.byType(AnimatedUbLogo)).alive,
      isTrue,
    );
  });

  testWidgets('segment meter clamps its semantic value', (tester) async {
    await pumpKit(tester, const SegmentMeter(filled: 9));
    expect(tester.getSemantics(find.byType(SegmentMeter)).value, '3 / 3');
  });
}
