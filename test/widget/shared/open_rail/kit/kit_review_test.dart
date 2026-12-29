// SPDX-License-Identifier: MIT
import 'dart:ui' show CheckedState, SemanticsRole, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/big_code.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/password_strength_meter.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_segmented.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/swipe_row.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import 'kit_behavior_test.dart' show pumpKit;

SwipeAction action(String label, VoidCallback callback) => SwipeAction(
  icon: Icons.star,
  label: label,
  tone: Colors.amber,
  toneContainer: Colors.amberAccent,
  onTriggered: callback,
);

void main() {
  testWidgets('unused swipe and secondary CTA dispose safely', (tester) async {
    await pumpKit(
      tester,
      Column(
        children: [
          SwipeRow(
            startAction: action('Delete', () {}),
            child: const Text('Row'),
          ),
          CtaButton(
            label: 'Cancel',
            variant: CtaVariant.secondary,
            onPressed: () {},
          ),
        ],
      ),
      reduce: false,
    );
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('swipe clamps, arms once, and returns after release', (
    tester,
  ) async {
    var calls = 0;
    var haptics = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'HapticFeedback.vibrate') haptics++;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pumpKit(
      tester,
      SwipeRow(
        endAction: action('Favorite', () => calls++),
        child: const SizedBox(height: 60, child: Text('Row')),
      ),
      reduce: false,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Row')),
    );
    await gesture.moveBy(const Offset(80, 0));
    await tester.pump();
    expect(calls, 0);
    await gesture.moveBy(const Offset(120, 0));
    await tester.pump();
    final offset = tester
        .widget<Transform>(
          find
              .descendant(
                of: find.byType(SwipeRow),
                matching: find.byType(Transform),
              )
              .last,
        )
        .transform
        .getTranslation()
        .x;
    expect(offset.abs(), lessThanOrEqualTo(AppLayout.swipeClamp));
    expect(haptics, 1);
    await gesture.up();
    await tester.pump();
    expect(calls, 1);
    await tester.pump(const Duration(milliseconds: 330));
    expect(
      tester
          .widget<Transform>(
            find
                .descendant(
                  of: find.byType(SwipeRow),
                  matching: find.byType(Transform),
                )
                .last,
          )
          .transform
          .getTranslation()
          .x,
      0,
    );
  });

  testWidgets(
    'swipe below arm never fires and returns immediately with reduced motion',
    (tester) async {
      var calls = 0;
      await pumpKit(
        tester,
        SwipeRow(
          endAction: action('Favorite', () => calls++),
          child: const SizedBox(height: 60, child: Text('Row')),
        ),
      );
      await tester.drag(find.text('Row'), const Offset(80, 0));
      await tester.pump();
      expect(calls, 0);
      expect(
        tester
            .widget<Transform>(
              find
                  .descendant(
                    of: find.byType(SwipeRow),
                    matching: find.byType(Transform),
                  )
                  .last,
            )
            .transform
            .getTranslation()
            .x,
        0,
      );
    },
  );

  testWidgets('cancelled armed swipe does not run its action', (tester) async {
    var calls = 0;
    await pumpKit(
      tester,
      SwipeRow(
        endAction: action('Favorite', () => calls++),
        child: const SizedBox(height: 60, child: Text('Row')),
      ),
      reduce: false,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Row')),
    );
    await gesture.moveBy(const Offset(110, 0));
    await tester.pump();
    await gesture.cancel();
    await tester.pump(const Duration(milliseconds: 330));
    expect(calls, 0);
  });

  testWidgets('vertical list still scrolls through swipe rows and taps work', (
    tester,
  ) async {
    var taps = 0;
    await pumpKit(
      tester,
      SizedBox(
        height: 300,
        child: ListView(
          children: [
            for (var i = 0; i < 30; i++)
              SwipeRow(
                endAction: action('Favorite', () {}),
                child: SizedBox(
                  height: 60,
                  child: InkWell(onTap: () => taps++, child: Text('Row $i')),
                ),
              ),
          ],
        ),
      ),
      reduce: false,
    );
    await tester.tap(find.text('Row 2'));
    expect(taps, 1);
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Row 2')),
    );
    for (var i = 0; i < 20; i++) {
      await gesture.moveBy(const Offset(1.5, -2.6));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(
      tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels,
      greaterThan(0),
    );
    await gesture.up();
  });

  testWidgets('both swipe semantics actions work', (tester) async {
    var start = 0;
    var end = 0;
    await pumpKit(
      tester,
      SwipeRow(
        startAction: action('Delete', () => start++),
        endAction: action('Favorite', () => end++),
        child: const Text('Row'),
      ),
    );
    final node = tester.getSemantics(find.byType(SwipeRow));
    final ids = node.getSemanticsData().customSemanticsActionIds!.toList();
    expect(ids.length, 2);
    for (final id in ids) {
      node.owner!.performAction(node.id, SemanticsAction.customAction, id);
    }
    await tester.pump();
    expect(start, 1);
    expect(end, 1);
  });

  testWidgets('CTA has one focus stop, presses, and mirrors Lucide arrow', (
    tester,
  ) async {
    var calls = 0;
    await pumpKit(
      tester,
      CtaButton(
        label: 'Go',
        trailingIcon: AppIcons.arrowForward,
        onPressed: () => calls++,
      ),
      direction: TextDirection.rtl,
      reduce: false,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<InkWell>(),
      isNotNull,
    );
    expect(find.byType(Transform), findsWidgets);
    await tester.tap(find.text('Go'));
    expect(calls, 1);
    final flipped = tester
        .widgetList<Transform>(
          find.ancestor(
            of: find.byIcon(AppIcons.arrowForward),
            matching: find.byType(Transform),
          ),
        )
        .any((t) => t.transform.storage[0] == -1);
    expect(flipped, isTrue);
  });

  testWidgets('two CTAs take exactly two tabs', (tester) async {
    await pumpKit(
      tester,
      Column(
        children: [
          CtaButton(label: 'A', onPressed: () {}),
          CtaButton(label: 'B', onPressed: () {}),
        ],
      ),
    );
    final labels = <String?>[];
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      labels.add(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<CtaButton>()
            ?.label,
      );
    }
    expect(labels, ['A', 'B']);
  });

  testWidgets('CTA disabled and busy semantics, press scale, reduced motion', (
    tester,
  ) async {
    await pumpKit(tester, const CtaButton(label: 'No'), reduce: false);
    expect(
      tester.getSemantics(find.byType(CtaButton)).flagsCollection.isEnabled,
      Tristate.isFalse,
    );
    expect(
      tester
          .widget<Opacity>(
            find
                .descendant(
                  of: find.byType(CtaButton),
                  matching: find.byType(Opacity),
                )
                .first,
          )
          .opacity,
      .5,
    );
    await pumpKit(
      tester,
      CtaButton(
        label: 'Go',
        busyLabel: 'Working',
        busy: true,
        onPressed: () {},
      ),
    );
    expect(tester.getSemantics(find.byType(CtaButton)).label, 'Working');
    await pumpKit(
      tester,
      CtaButton(label: 'Go', onPressed: () {}),
      reduce: false,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Go')),
    );
    await tester.pump(const Duration(milliseconds: 60));
    expect(
      tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale,
      .985,
    );
    await gesture.up();
    await pumpKit(tester, CtaButton(label: 'Go', onPressed: () {}));
    final reducedGesture = await tester.startGesture(
      tester.getCenter(find.text('Go')),
    );
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 1);
    await reducedGesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(ShaderMask), findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('key state borders, semantics, scan and reduced motion', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await pumpKit(
      tester,
      KeyField(
        controller: controller,
        label: 'API key',
        state: KeyFieldState.ok,
      ),
    );
    final ok =
        tester
                .widget<AnimatedContainer>(find.byType(AnimatedContainer).first)
                .decoration
            as BoxDecoration;
    final c = tester.element(find.byType(KeyField)).chroma;
    expect(ok.border!.top.color, c.success.withValues(alpha: .55));
    await pumpKit(
      tester,
      KeyField(
        controller: controller,
        label: 'API key',
        state: KeyFieldState.bad,
      ),
      reduce: false,
    );
    await tester.pump(const Duration(milliseconds: 100));
    final bad =
        tester
                .widget<AnimatedContainer>(find.byType(AnimatedContainer).first)
                .decoration
            as BoxDecoration;
    expect(bad.border!.top.color, c.danger);
    expect(
      tester
          .widget<Transform>(find.byType(Transform).first)
          .transform
          .getTranslation()
          .x,
      isNot(0),
    );
    expect(
      tester.getSemantics(find.byType(TextField)).label,
      contains('API key'),
    );
    final eye = tester.getSemantics(find.byType(IconButton));
    expect(eye.flagsCollection.isToggled, Tristate.isFalse);
    await tester.tap(find.byType(IconButton));
    await tester.pump();
    expect(
      tester.getSemantics(find.byType(IconButton)).flagsCollection.isToggled,
      Tristate.isTrue,
    );
    await tester.pumpWidget(const SizedBox());
    await pumpKit(
      tester,
      KeyField(controller: controller, state: KeyFieldState.busy),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('key input is centered in its frame', (tester) async {
    final controller = TextEditingController(text: 'sk-test');
    addTearDown(controller.dispose);
    await pumpKit(tester, KeyField(controller: controller));
    final editable = tester.renderObject<RenderEditable>(
      find.byElementPredicate(
        (element) =>
            element is RenderObjectElement &&
            element.renderObject is RenderEditable,
      ),
    );
    final glyphBox = editable
        .getBoxesForSelection(
          const TextSelection(baseOffset: 0, extentOffset: 1),
        )
        .single
        .toRect();
    final glyphLineCenter = editable.localToGlobal(glyphBox.center).dy;
    final frameCenter = tester
        .getCenter(find.byType(AnimatedContainer).first)
        .dy;
    expect(
      (glyphLineCenter - frameCenter).abs(),
      lessThan(1.5),
      reason:
          'glyph=${editable.localToGlobal(glyphBox.center)} '
          'frame=${tester.getRect(find.byType(AnimatedContainer).first)}',
    );
  });

  testWidgets(
    'key scan ticks only with motion and focused border uses accent',
    (tester) async {
      final controller = TextEditingController();
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      await pumpKit(
        tester,
        KeyField(
          controller: controller,
          focusNode: focus,
          state: KeyFieldState.busy,
        ),
        reduce: false,
      );
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpWidget(const SizedBox());
      await pumpKit(tester, KeyField(controller: controller, focusNode: focus));
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      final decoration =
          tester
                  .widget<AnimatedContainer>(
                    find.byType(AnimatedContainer).first,
                  )
                  .decoration
              as BoxDecoration;
      expect(
        decoration.border!.top.color,
        tester.element(find.byType(KeyField)).chroma.accent,
      );
    },
  );

  testWidgets('stagger cap and disposal leave no timers', (tester) async {
    await pumpKit(
      tester,
      const StaggeredReveal(index: 30, child: Text('Last')),
      reduce: false,
    );
    await tester.pump(const Duration(milliseconds: 575));
    expect(tester.widget<Opacity>(find.byType(Opacity).first).opacity, 0);
    await tester.pump(const Duration(milliseconds: 321));
    expect(tester.widget<Opacity>(find.byType(Opacity).first).opacity, 1);
    await pumpKit(
      tester,
      const StaggeredReveal(index: 10, child: Text('Other')),
      reduce: false,
    );
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('state tones and composer drop target use their token fills', (
    tester,
  ) async {
    for (final tone in StateCardTone.values) {
      await pumpKit(
        tester,
        StateCard(icon: Icons.check, tone: tone, title: 'State'),
      );
      expect(find.byType(OpenCornerBox), findsOneWidget);
      expect(find.byType(DecoratedBox), findsWidgets);
    }
    await pumpKit(
      tester,
      const ComposerCardFrame(
        focused: false,
        dropTarget: true,
        child: SizedBox(height: 40),
      ),
    );
    final frame = tester.widget<OpenCornerBox>(find.byType(OpenCornerBox));
    expect(frame.hot, isTrue);
    final c = tester.element(find.byType(ComposerCardFrame)).chroma;
    expect(frame.borderColor, c.accent);
    expect(frame.background, Color.alphaBlend(c.accentContainer, c.surface));
  });

  testWidgets(
    'big code reveals each character, or all at once without motion',
    (tester) async {
      await pumpKit(tester, const BigCode(code: 'ABCD'), reduce: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        tester.widgetList<Opacity>(find.byType(Opacity)).elementAt(3).opacity,
        0,
      );
      await pumpKit(tester, const BigCode(code: 'ABCD'));
      expect(
        tester
            .widgetList<Opacity>(find.byType(Opacity))
            .every((o) => o.opacity == 1),
        isTrue,
      );
    },
  );

  testWidgets('big code stays on one row at double text size', (tester) async {
    await pumpKit(
      tester,
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: const BigCode(code: 'WDJB-MJHT'),
        ),
      ),
    );
    expect(find.byType(Wrap), findsNothing);
    expect(find.byType(FittedBox), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('big code box hugs its content in a tall parent', (tester) async {
    await pumpKit(
      tester,
      const SizedBox(height: 600, child: BigCode(code: 'ABCD')),
    );
    final box = find.descendant(
      of: find.byType(BigCode),
      matching: find.byType(Container),
    );
    expect(tester.getSize(box).height, lessThan(150));
  });

  testWidgets('segmented arrows follow visual RTL and radio is checked', (
    tester,
  ) async {
    var selected = 1;
    await pumpKit(
      tester,
      StatefulBuilder(
        builder: (context, setState) => PillSegmented(
          segments: const [
            PillSegment(value: 0, label: 'First'),
            PillSegment(value: 1, label: 'Second'),
            PillSegment(value: 2, label: 'Third'),
          ],
          value: selected,
          onChanged: (v) => setState(() => selected = v),
        ),
      ),
      direction: TextDirection.rtl,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(selected, 0);
    final group = tester.getSemantics(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.role == SemanticsRole.radioGroup,
      ),
    );
    expect(group.getSemanticsData().role, SemanticsRole.radioGroup);
    expect(
      tester.getSemantics(find.text('First')).flagsCollection.isChecked,
      CheckedState.isTrue,
    );
    await pumpKit(
      tester,
      RadioCard(value: 1, groupValue: 1, title: 'English', onChanged: (_) {}),
    );
    expect(
      tester
          .getSemantics(find.byType(RadioCard<int>))
          .flagsCollection
          .isChecked,
      CheckedState.isTrue,
    );
  });

  testWidgets('segmented arrow moves focus with selection', (tester) async {
    var selected = 0;
    await pumpKit(
      tester,
      StatefulBuilder(
        builder: (context, setState) => PillSegmented(
          segments: const [
            PillSegment(value: 0, label: 'First'),
            PillSegment(value: 1, label: 'Second'),
          ],
          value: selected,
          onChanged: (value) => setState(() => selected = value),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(selected, 1);
    final focusedButton = FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<InkWell>();
    final selectedButton = tester
        .element(find.text('Second'))
        .findAncestorWidgetOfExactType<InkWell>();
    expect(focusedButton, same(selectedButton));
  });

  testWidgets('password meter uses danger, warning, success', (tester) async {
    for (final count in [1, 2, 3]) {
      await pumpKit(
        tester,
        PasswordStrengthMeter(criteriaMet: count, semanticLabel: 'Strength'),
      );
      final chroma = tester.element(find.byType(PasswordStrengthMeter)).chroma;
      final expected = count == 1
          ? chroma.danger
          : count == 2
          ? chroma.warning
          : chroma.success;
      final box =
          tester
                  .widget<AnimatedContainer>(
                    find.byType(AnimatedContainer).first,
                  )
                  .decoration
              as BoxDecoration;
      expect(box.color, expected);
    }
  });

  testWidgets('keyboard focus draws above card, pill and segment fills', (
    tester,
  ) async {
    final targets = <Widget>[
      OptionCard(icon: Icons.shield, title: 'Option', onTap: () {}),
      RadioCard(value: 0, groupValue: 1, title: 'Radio', onChanged: (_) {}),
      PillSegmented(
        segments: const [
          PillSegment(value: 0, label: 'Day'),
          PillSegment(value: 1, label: 'Year'),
        ],
        value: 0,
        onChanged: (_) {},
      ),
      PillChip(label: 'Pill', onTap: () {}),
    ];
    for (final target in targets) {
      await pumpKit(tester, target);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        tester
            .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
            .any((container) => container.foregroundDecoration != null),
        isTrue,
      );
    }
  });

  testWidgets('state card tile uses the right tone containers', (tester) async {
    for (final tone in StateCardTone.values) {
      await pumpKit(
        tester,
        StateCard(icon: Icons.check, tone: tone, title: 'State'),
      );
      final c = tester.element(find.byType(StateCard)).chroma;
      final expected = switch (tone) {
        StateCardTone.acc => c.accentContainer,
        StateCardTone.ok => c.successContainer,
        StateCardTone.warn => c.warningContainer,
        StateCardTone.danger => c.dangerContainer,
      };
      final boxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byType(StateCard),
          matching: find.byType(DecoratedBox),
        ),
      );
      expect(
        boxes.any((box) => (box.decoration as BoxDecoration).color == expected),
        isTrue,
      );
    }
  });

  testWidgets('state card bounds its trailing action at double text size', (
    tester,
  ) async {
    await pumpKit(
      tester,
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: StateCard(
            icon: Icons.check,
            tone: StateCardTone.ok,
            title: 'Ready',
            trailing: TextButton(
              onPressed: () {},
              child: const Text('Manage connection'),
            ),
          ),
        ),
      ),
    );
    final title = tester.renderObject<RenderParagraph>(find.text('Ready'));
    expect(
      title.size.width,
      greaterThanOrEqualTo(title.getMinIntrinsicWidth(double.infinity)),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('pill chip speaks its label once', (tester) async {
    await pumpKit(tester, PillChip(label: 'Fav', onTap: () {}));
    expect(tester.getSemantics(find.byType(PillChip)).label, 'Fav');
  });
}
