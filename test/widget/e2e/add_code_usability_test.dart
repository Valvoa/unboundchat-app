// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/add_code_input.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_input_formatter.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/design_golden_harness.dart';
import '../../support/add_code_actions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const awakeChannel = MethodChannel('com.marko.unboundchat/screen_awake');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(
    () => messenger.setMockMethodCallHandler(awakeChannel, (_) async => null),
  );
  tearDown(() => messenger.setMockMethodCallHandler(awakeChannel, null));
  setUpAll(loadDesignGoldenFonts);
  const code = 'K7F2-9QXD-M4PA-7RHT';

  test(
    'formatter retains symbol position for insertion, deletion and paste',
    () {
      const formatter = AddCodeInputFormatter();
      TextEditingValue edit(String text, int offset) =>
          formatter.formatEditUpdate(
            TextEditingValue.empty,
            TextEditingValue(
              text: text,
              selection: TextSelection.collapsed(offset: offset),
            ),
          );
      expect(edit('k7f29', 5).text, 'K7F2-9');
      expect(edit('k7f29', 5).selection.baseOffset, 6);
      expect(edit('k7f29qxd', 4).selection.baseOffset, 4);
      expect(edit('k7f2-9qx', 8).selection.baseOffset, 8);
      const pasted = 'Your code:\n$code\nUse it on the other device.';
      expect(edit(pasted, pasted.length).text, code);
      expect(edit(pasted, pasted.length).selection.baseOffset, code.length);
    },
  );

  Future<void> page(
    WidgetTester tester,
    TestAddCodeActions actions, {
    bool mobile = false,
    String? binding,
  }) async {
    final controller = AddCodeController((ref) => actions);

    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: mobile
          ? DesignGoldenFormFactor.mobile
          : DesignGoldenFormFactor.desktop,
      overrides: [addCodeControllerProvider.overrideWith2((_) => controller)],
      home: AddCodePage(binding: binding),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Continue waits for 16 valid symbols and IME done submits canonical code',
    (tester) async {
      final actions = TestAddCodeActions();
      await page(tester, actions);
      final field = find.byType(TextFormField);
      for (final incomplete in ['k7f2', '${code}A', 'K7F2-9QXD-M4PA-7RH0']) {
        await tester.enterText(field, incomplete);
        await tester.pump();
        expect(
          tester
              .widget<CtaButton>(find.widgetWithText(CtaButton, 'Continue'))
              .onPressed,
          isNull,
        );
        await tester.testTextInput.receiveAction(TextInputAction.done);
        expect(actions.submitted, isNull);
      }
      await tester.enterText(field, 'k7f2 9qxd_m4pa.7rht');
      await tester.pump();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        code,
      );
      expect(
        tester
            .widget<CtaButton>(find.widgetWithText(CtaButton, 'Continue'))
            .onPressed,
        isNotNull,
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(actions.submitted, code);
    },
  );

  testWidgets('clipboard paste uses the same normalization', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': 'Your code:\n k7f2 9qxd m4pa 7rht.'};
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final actions = TestAddCodeActions();
    await page(tester, actions);
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      code,
    );
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(actions.submitted, code);
    actions.submitted = null;
    await tester.tap(find.byType(TextFormField));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(actions.submitted, code);
  });

  for (final phase in [
    AddCodePhase.unconfirmed,
    AddCodePhase.unavailable,
    AddCodePhase.unknown,
  ]) {
    testWidgets('uncertain B result stays pending: ${phase.name}', (
      tester,
    ) async {
      await page(tester, TestAddCodeActions()..view = AddCodeView(phase));
      expect(find.text('Checking…'), findsOneWidget);
      expect(find.textContaining("We couldn't confirm"), findsNothing);
      expect(find.textContaining("This code didn't work"), findsNothing);
    });
  }

  testWidgets(
    'mobile entry offers scanning then explicit manual entry; desktop enters directly',
    (tester) async {
      await page(tester, TestAddCodeActions(), mobile: true);
      expect(find.text('Scan QR code'), findsOneWidget);
      expect(find.byType(TextFormField), findsNothing);
      await tester.tap(find.text('Enter code instead'));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsOneWidget);
      expect(find.text('Scan QR code'), findsNothing);
    },
  );

  testWidgets('owner QR follows the live offer and has a light quiet zone', (
    tester,
  ) async {
    final actions = TestAddCodeActions()
      ..view = const AddCodeView(AddCodePhase.showingCode, code: code);
    await page(tester, actions, binding: 'owner');
    QrImageView qr() => tester.widget<QrImageView>(find.byType(QrImageView));
    expect(qr().size, 260);
    expect(qr().backgroundColor, Colors.white);
    expect(qr().padding, const EdgeInsets.all(32));
    QrPainter painter() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<QrPainter>()
        .single;
    final before = await tester.runAsync(() => painter().toImageData(128));
    final expected = await tester.runAsync(
      () => QrPainter(
        data: encodeAddCodePayload(code),
        version: QrVersions.auto,
        gapless: true,
      ).toImageData(128),
    );
    expect(before!.buffer.asUint8List(), expected!.buffer.asUint8List());
    actions.view = const AddCodeView(
      AddCodePhase.showingCode,
      code: 'H4AB-CDEF-GHJK-LMNP',
    );
    actions.onChanged();
    await tester.pump();
    final after = await tester.runAsync(() => painter().toImageData(128));
    final expectedAfter = await tester.runAsync(
      () => QrPainter(
        data: encodeAddCodePayload('H4AB-CDEF-GHJK-LMNP'),
        version: QrVersions.auto,
        gapless: true,
      ).toImageData(128),
    );
    expect(after!.buffer.asUint8List(), expectedAfter!.buffer.asUint8List());
    expect(
      before.buffer.asUint8List(),
      isNot(equals(after.buffer.asUint8List())),
    );
    expect(find.textContaining('H4AB-CDEF'), findsOneWidget);
  });

  testWidgets('standard header keeps title after full Back hit area', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.dark,
      formFactor: DesignGoldenFormFactor.mobile,
      textScale: 1.3,
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) => const AddCodeScreen(
                screen: AddCodeFrame.a2,
                sas: '4f2a91c37de0',
              ),
            ),
          ),
          child: const Text('Open'),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final back = find.byType(BackButton);
    final title = find.text('Check the safety code');
    expect(tester.getSize(back).shortestSide, greaterThanOrEqualTo(44));
    expect(
      tester.getTopLeft(title).dx,
      greaterThanOrEqualTo(tester.getTopRight(back).dx),
    );
    expect(find.byTooltip('Back'), findsOneWidget);
    await tester.tapAt(tester.getTopLeft(back) + const Offset(40, 25));
    await tester.pumpAndSettle();
    expect(find.byType(AddCodeScreen), findsNothing);
    expect(PlatformUI.isMobile, isTrue);
  });
}
