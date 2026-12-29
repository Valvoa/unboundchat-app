// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';
import '../../helpers/design_golden_harness.dart';
import 'add_code_golden_capture.dart';

const _deviceCode = 'K7F2-9QXD-M4PA-7RHT';
const _safetyCode = '4F2A-91C3-7DE0';
const _phone = Size(360, 720);
const _desktop = Size(1280, 800);
const _captionHeight = AppLayout.hitTarget;
const _gap = AppSpacing.xl;
const _boardKey = ValueKey('proposal-board');

enum _Screen { a1, a2, a3, b0, b1Empty, b1Filled, b1Error, b2, b3, b3b, b4 }

class _Copy {
  const _Copy(this.ru);
  final bool ru;

  String get add => ru ? 'Добавить другое устройство' : 'Add another device';
  String get yourCode => ru ? 'Ваш код' : 'Your code';
  String get copy => ru ? 'Копировать' : 'Copy';
  String get instructions => ru
      ? 'На другом устройстве откройте Агенты → Подключить агента с другого устройства. Отсканируйте QR-код или введите этот код.'
      : 'On your other device, open Agents → Connect an agent you use on another device. Scan this QR code or enter this code.';
  String get waiting =>
      ru ? 'Ждём другое устройство…' : 'Waiting for your other device…';
  String get expires => ru ? 'Действует 9:41' : 'Works for 9:41';
  String get cancel => ru ? 'Отмена' : 'Cancel';
  String get compareTitle =>
      ru ? 'Проверьте код безопасности' : 'Check the safety code';
  String get compareHelp => ru
      ? 'На другом устройстве появился код безопасности. Убедитесь, что он такой же, и подтвердите на обоих устройствах.'
      : 'Your other device shows a safety code. Make sure it is the same — then confirm on both devices.';
  String get match => ru ? 'Совпадает — добавить' : 'They match — add device';
  String get mismatch => ru ? 'Не совпадает' : "They don't match";
  String get caution => ru
      ? 'Добавляйте только устройство, которое у вас в руках.'
      : 'Only add a device you are holding.';
  String get added => ru ? 'Устройство добавлено' : 'Device added';
  String get addedHelp => ru
      ? 'Теперь оно может читать и отправлять сообщения этому агенту.'
      : 'It can now read and send messages to this agent.';
  String get done => ru ? 'Готово' : 'Done';
  String get server => ru ? 'Настроить новый сервер' : 'Set up a new server';
  String get otherDevice => ru
      ? 'Подключить агента с другого устройства'
      : 'Connect an agent you use on another device';
  String get otherDeviceHelp => ru
      ? 'Введите код с того устройства'
      : 'Enter the code shown on that device';
  String get enter => ru ? 'Введите код' : 'Enter the code';
  String get paste => ru ? 'Вставить' : 'Paste';
  String get findCode => ru
      ? 'На устройстве, где уже есть этот агент: откройте агента → Устройства → Добавить другое устройство.'
      : 'On the device that already has this agent: open the agent → Devices → Add another device.';
  String get next => ru ? 'Продолжить' : 'Continue';
  String get typo => ru
      ? 'Проверьте код: похоже, одна буква неверная.'
      : 'Check the code — one letter looks wrong.';
  String get checking => ru ? 'Проверяем…' : 'Checking…';
  String get confirmHelp => ru
      ? 'На другом устройстве появился код безопасности. Убедитесь, что он такой же:'
      : 'Your other device shows a safety code. Make sure it is the same:';
  String get confirmMatch => ru ? 'Совпадает' : 'They match';
  String get failed => ru
      ? 'Код не подошёл. Возможно, он истёк. Создайте новый на другом устройстве.'
      : "This code didn't work. It may have expired. Make a new one on your other device.";
  String get newCode => ru ? 'Ввести новый код' : 'Enter a new code';

  String caption(_Screen screen) => switch (screen) {
    _Screen.a1 => 'A1 · ${ru ? 'Показать код' : 'Show code'}',
    _Screen.a2 => 'A2 · ${ru ? 'Сравнить' : 'Compare'}',
    _Screen.a3 => 'A3 · ${ru ? 'Готово' : 'Done'}',
    _Screen.b0 => 'B0 · ${ru ? 'Выбор подключения' : 'Entry row'}',
    _Screen.b1Empty => 'B1 · ${ru ? 'Пустое поле' : 'Empty'}',
    _Screen.b1Filled => 'B1 · ${ru ? 'Код введён' : 'Filled'}',
    _Screen.b1Error => 'B1 · ${ru ? 'Ошибка' : 'Error'}',
    _Screen.b2 => 'B2 · ${ru ? 'Проверка' : 'Checking'}',
    _Screen.b3 => 'B3 · ${ru ? 'Сравнить' : 'Compare'}',
    _Screen.b3b => 'B3b · ${ru ? 'Ожидание' : 'Waiting'}',
    _Screen.b4 => 'B4 · ${ru ? 'Код не подошёл' : 'Error'}',
  };
}

void _previewAction() {}

class _ProposalScreen extends StatelessWidget {
  const _ProposalScreen(this.screen, this.copy);
  final _Screen screen;
  final _Copy copy;
  @override
  Widget build(BuildContext context) => AddCodeScreen(
    screen: AddCodeFrame.values.byName(screen.name),
    deviceCode: _deviceCode,
    sas: '4f2a91c37de0',
    remaining: const Duration(minutes: 9, seconds: 41),
    onPrimary: _previewAction,
    onServer: _previewAction,
    onMismatch: _previewAction,
    onCopy: _previewAction,
    onCancel: _previewAction,
    onPaste: _previewAction,
    onDone: _previewAction,
    onNewCode: _previewAction,
  );
}

class _Board extends StatelessWidget {
  const _Board({required this.copy, required this.desktop});
  final _Copy copy;
  final bool desktop;

  @override
  Widget build(BuildContext context) => AppCanvas(
    child: Padding(
      padding: const EdgeInsets.all(_gap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _row(
            context,
            desktop
                ? [_Screen.a1, _Screen.b1Filled]
                : [_Screen.a1, _Screen.a2, _Screen.a3],
          ),
          if (!desktop) ...[
            const SizedBox(height: _gap),
            _row(context, _Screen.values.skip(3).toList()),
          ],
        ],
      ),
    ),
  );

  Widget _row(BuildContext context, List<_Screen> screens) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (var i = 0; i < screens.length; i++) ...[
        if (i > 0) const SizedBox(width: _gap),
        SizedBox(
          width: desktop ? _desktop.width : _phone.width,
          child: Column(
            children: [
              SizedBox(
                height: _captionHeight,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    copy.caption(screens[i]),
                    style: AppTypography.rowTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
              ),
              SizedBox.fromSize(
                size: desktop ? _desktop : _phone,
                child: MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    size: desktop ? _desktop : _phone,
                    padding: EdgeInsets.zero,
                  ),
                  child: ClipRect(child: _ProposalScreen(screens[i], copy)),
                ),
              ),
            ],
          ),
        ),
      ],
    ],
  );
}

Future<void> _pump(
  WidgetTester tester, {
  required Widget child,
  required Size size,
  required Brightness brightness,
  bool desktop = false,
  bool ru = false,
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await pumpDesignGolden(
    tester,
    brightness: brightness,
    formFactor: desktop
        ? DesignGoldenFormFactor.desktop
        : DesignGoldenFormFactor.mobile,
    home: Builder(
      builder: (context) => Localizations.override(
        context: context,
        locale: Locale(ru ? 'ru' : 'en'),
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: Material(
            child: RepaintBoundary(key: _boardKey, child: child),
          ),
        ),
      ),
    ),
  );
}

void _expectUnclippedText(WidgetTester tester) {
  for (final element in find.byType(RichText).evaluate()) {
    final paragraph = element.renderObject! as RenderParagraph;
    expect(
      paragraph.didExceedMaxLines,
      isFalse,
      reason: (element.widget as RichText).text.toPlainText(),
    );
    expect(
      paragraph.getMaxIntrinsicHeight(paragraph.size.width),
      lessThanOrEqualTo(paragraph.size.height + 1),
      reason:
          'Text must fit vertically: '
          '${(element.widget as RichText).text.toPlainText()}',
    );
  }
  for (final element in find.byType(EditableText).evaluate()) {
    final editable = element.widget as EditableText;
    final render = tester
        .state<EditableTextState>(find.byWidget(editable))
        .renderEditable;
    expect(
      render.maxScrollExtent,
      0,
      reason: 'Code must fit without scrolling: ${editable.controller.text}',
    );
    var offset = 0;
    for (final line in editable.controller.text.split('\n')) {
      if (line.isNotEmpty) {
        expect(
          render.getLocalRectForCaret(TextPosition(offset: offset)).top,
          render
              .getLocalRectForCaret(
                TextPosition(offset: offset + line.length - 1),
              )
              .top,
          reason: 'Code groups must stay on their intended line: $line',
        );
      }
      offset += line.length + 1;
    }
  }
}

void _expectDeviceFrames(WidgetTester tester) {
  for (final element in find.byType(_ProposalScreen).evaluate()) {
    final screen = element.widget as _ProposalScreen;
    final frame = find.byWidget(screen);
    final input = find.descendant(
      of: frame,
      matching: find.byType(TextFormField),
    );
    if (screen.screen == _Screen.a1) {
      final code = tester.widget<SelectableText>(
        find.descendant(of: frame, matching: find.byType(SelectableText)),
      );
      expect(code.data!.replaceAll('\n', '-'), _deviceCode);
      expect(code.style!.fontSize, AppTypography.bigCode.fontSize);
    } else if (screen.screen == _Screen.a2 ||
        screen.screen == _Screen.b3 ||
        screen.screen == _Screen.b3b) {
      expect(
        find.descendant(
          of: frame,
          matching: find.text(screen.copy.compareTitle),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: frame,
          matching: find.text(
            screen.screen == _Screen.a2
                ? screen.copy.compareHelp
                : screen.copy.confirmHelp,
          ),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<SelectableText>(
              find.descendant(of: frame, matching: find.byType(SelectableText)),
            )
            .data,
        _safetyCode,
      );
      final buttons = find.descendant(
        of: frame,
        matching: find.byType(CtaButton),
      );
      if (screen.screen == _Screen.b3b) {
        expect(buttons, findsNothing);
        expect(
          find.descendant(of: frame, matching: find.text(screen.copy.waiting)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: frame, matching: find.byType(PixelHopIndicator)),
          findsOneWidget,
        );
      } else {
        final actions = tester.widgetList<CtaButton>(buttons).toList();
        expect(actions, hasLength(2));
        expect(
          actions.first.label,
          screen.screen == _Screen.a2
              ? screen.copy.match
              : screen.copy.confirmMatch,
        );
        expect(actions.last.label, screen.copy.mismatch);
        expect(actions.first.onPressed, isNotNull);
        expect(actions.last.onPressed, isNotNull);
        expect(actions.last.variant, CtaVariant.secondary);
        expect(
          find.descendant(of: frame, matching: find.byType(PixelHopIndicator)),
          findsNothing,
        );
      }
    } else if (input.evaluate().isNotEmpty) {
      final field = tester.widget<TextFormField>(input);
      final editable = tester.widget<EditableText>(
        find.descendant(of: input, matching: find.byType(EditableText)),
      );
      expect(editable.style.fontSize, AppTypography.bigCode.fontSize);
      expect(
        editable.controller.text.replaceAll('\n', '-'),
        screen.screen == _Screen.b1Empty ? '' : _deviceCode,
      );
      final paste = find.descendant(
        of: frame,
        matching: find.byType(TextButton),
      );
      expect(tester.getTopLeft(paste).dx, tester.getTopLeft(input).dx);
      expect(
        tester.getTopLeft(paste).dy,
        greaterThan(tester.getTopLeft(input).dy),
      );
      expect(
        tester.getSize(input).width,
        tester
            .getSize(
              find.ancestor(of: input, matching: find.byType(Column)).first,
            )
            .width,
      );
      expect(field.enabled, screen.screen != _Screen.b2);
      if (screen.screen == _Screen.b2) {
        expect(
          find.descendant(of: frame, matching: find.text(screen.copy.enter)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: frame, matching: find.byType(CtaButton)),
          findsNothing,
        );
        expect(
          find.descendant(of: frame, matching: find.text(screen.copy.checking)),
          findsOneWidget,
        );
        expect(tester.widget<TextButton>(paste).onPressed, isNull);
      }
    }
  }
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final ru in [false, true]) {
      final locale = ru ? 'ru' : 'en';
      testWidgets('owner board $locale ${brightness.name}', (tester) async {
        await _pump(
          tester,
          size: Size(
            _gap * 2 +
                (_Screen.values.length - 3) * _phone.width +
                (_Screen.values.length - 4) * _gap,
            _gap * 3 + 2 * (_phone.height + _captionHeight),
          ),
          brightness: brightness,
          ru: ru,
          child: _Board(copy: _Copy(ru), desktop: false),
        );
        await captureAddCodeGolden(
          tester,
          find.byKey(_boardKey),
          'add_code_reference/add_device_board_${locale}_${brightness.name}',
        );
        expect(tester.takeException(), isNull);
        _expectUnclippedText(tester);
        _expectDeviceFrames(tester);
        await expectLater(
          find.byKey(_boardKey),
          matchesGoldenFile(
            'goldens/add_code_reference/add_device_board_${locale}_${brightness.name}.png',
          ),
        );
      });
    }
    testWidgets('owner desktop ${brightness.name}', (tester) async {
      await _pump(
        tester,
        size: Size(
          _gap * 3 + 2 * _desktop.width,
          _gap * 2 + _desktop.height + _captionHeight,
        ),
        brightness: brightness,
        desktop: true,
        child: const _Board(copy: _Copy(false), desktop: true),
      );
      await captureAddCodeGolden(
        tester,
        find.byKey(_boardKey),
        'add_code_reference/add_device_desktop_${brightness.name}',
      );
      expect(tester.takeException(), isNull);
      _expectUnclippedText(tester);
      _expectDeviceFrames(tester);
      await expectLater(
        find.byKey(_boardKey),
        matchesGoldenFile(
          'goldens/add_code_reference/add_device_desktop_${brightness.name}.png',
        ),
      );
    });
  }

  for (final screen in [
    _Screen.a1,
    _Screen.a2,
    _Screen.b1Empty,
    _Screen.b1Filled,
    _Screen.b1Error,
    _Screen.b2,
    _Screen.b3,
    _Screen.b3b,
  ]) {
    for (final ru in [false, true]) {
      for (final brightness in Brightness.values) {
        testWidgets('${screen.name} 320px text 1.3 ${ru ? 'ru' : 'en'} '
            '${brightness.name} has no overflow', (tester) async {
          final copy = _Copy(ru);
          await _pump(
            tester,
            size: const Size(320, 720),
            brightness: brightness,
            ru: ru,
            textScale: 1.3,
            child: _ProposalScreen(screen, copy),
          );
          expect(tester.takeException(), isNull);
          _expectUnclippedText(tester);
          _expectDeviceFrames(tester);
          expect(PlatformUI.isDesktop, isFalse);
          expect(
            MediaQuery.textScalerOf(
              tester.element(find.byType(AddCodeScreen)),
            ).scale(10),
            13,
          );
          if (screen == _Screen.a1) {
            expect(find.byType(SelectableText), findsOneWidget);
            expect(find.text('K7F2-9QXD\nM4PA-7RHT'), findsOneWidget);
          } else if (screen == _Screen.b1Empty ||
              screen == _Screen.b1Filled ||
              screen == _Screen.b1Error) {
            final cta = tester.widget<CtaButton>(find.byType(CtaButton));
            expect(cta.onPressed == null, screen == _Screen.b1Empty);
            expect(
              find.text(copy.typo),
              screen == _Screen.b1Error ? findsOneWidget : findsNothing,
            );
          }
          for (final target in [
            find.byType(IconButton),
            find.byType(TextButton),
            find.byType(CtaButton),
            find.byType(TextFormField),
          ]) {
            for (final element in target.evaluate()) {
              final size = tester.getSize(find.byWidget(element.widget));
              expect(size.width, greaterThanOrEqualTo(AppLayout.hitTarget));
              expect(size.height, greaterThanOrEqualTo(AppLayout.hitTarget));
            }
          }
        });
      }
    }
  }
}
