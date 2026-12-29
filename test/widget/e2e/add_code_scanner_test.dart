// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_scanner.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/silent_error_log_capture.dart';
import 'add_code_golden_capture.dart';

void _reviewAction() {}

class _Camera extends MobileScannerController {
  _Camera({this.denied = false, this.failure}) : super(autoStart: false);
  final bool denied;
  final String? failure;
  final captures = StreamController<BarcodeCapture>.broadcast();
  int starts = 0, stops = 0;
  bool closed = false;
  @override
  Stream<BarcodeCapture> get barcodes => captures.stream;
  @override
  Widget buildCameraView() => const SizedBox.expand();
  @override
  Future<void> start({
    CameraFacing? cameraDirection,
    CameraLensType? cameraLensType,
  }) async {
    starts++;
    if (failure == 'start') throw StateError('private-canary');
    value = value.copyWith(
      isInitialized: true,
      isRunning: !denied,
      size: const Size(400, 400),
      torchState: TorchState.off,
      error: denied
          ? const MobileScannerException(
              errorCode: MobileScannerErrorCode.permissionDenied,
            )
          : null,
    );
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> toggleTorch() async {
    if (failure == 'torch') throw StateError('private-canary');
    value = value.copyWith(torchState: TorchState.on);
  }

  @override
  Future<void> dispose() async {
    closed = true;
    await captures.close();
    await super.dispose();
  }

  void scan(String text) =>
      captures.add(BarcodeCapture(barcodes: [Barcode(rawValue: text)]));
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  late SilentErrorLogCapture logs;
  setUp(() {
    logs = SilentErrorLogCapture()..install();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.steenbakker.mobile_scanner/scanner/method'),
          (_) async => null,
        );
  });
  tearDown(() => logs.clear());

  Future<void> open(
    WidgetTester tester,
    _Camera camera, {
    ValueChanged<String?>? result,
    Brightness brightness = Brightness.dark,
    Locale locale = const Locale('en'),
    double textScale = 1,
  }) async {
    await pumpDesignGolden(
      tester,
      brightness: brightness,
      formFactor: DesignGoldenFormFactor.mobile,
      locale: locale,
      textScale: textScale,
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            child: const Text('Open scanner'),
            onPressed: () async {
              final code = await Navigator.of(context).push<String>(
                MaterialPageRoute(
                  builder: (_) => RepaintBoundary(
                    key: const ValueKey('scanner-review'),
                    child: AddCodeScanner(controller: camera),
                  ),
                ),
              );
              result?.call(code);
            },
          ),
        ),
      ),
    );
    expect(camera.starts, 0);
    await tester.tap(find.text('Open scanner'));
    await tester.pumpAndSettle();
  }

  for (final brightness in Brightness.values) {
    for (final language in ['en', 'ru']) {
      final suffix = '${brightness.name}_$language';
      testWidgets('mobile scan entry review $suffix', (tester) async {
        tester.view.physicalSize = const Size(360, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          locale: Locale(language),
          textScale: 1.3,
          home: const RepaintBoundary(
            key: ValueKey('entry-review'),
            child: AddCodeScreen(
              screen: AddCodeFrame.bScan,
              onScan: _reviewAction,
              onEnterCode: _reviewAction,
            ),
          ),
        );
        await captureAddCodeGolden(
          tester,
          find.byKey(const ValueKey('entry-review')),
          'add_code_scan_entry_$suffix',
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const ValueKey('entry-review')),
          matchesGoldenFile('goldens/add_code_scan_entry_$suffix.png'),
        );
      });
      testWidgets('mobile scanner review $suffix', (tester) async {
        tester.view.physicalSize = const Size(360, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await open(
          tester,
          _Camera(),
          brightness: brightness,
          locale: Locale(language),
          textScale: 1.3,
        );
        await captureAddCodeGolden(
          tester,
          find.byKey(const ValueKey('scanner-review')),
          'add_code_scanner_$suffix',
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const ValueKey('scanner-review')),
          matchesGoldenFile('goldens/add_code_scanner_$suffix.png'),
        );
      });
    }
  }

  testWidgets('scan entry always exposes a 44px back control and scan help', (
    tester,
  ) async {
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const AddCodeScreen(screen: AddCodeFrame.bScan),
    );
    expect(find.byType(BackButton), findsOneWidget);
    final size = tester.getSize(find.byType(BackButton));
    expect(size.width, greaterThanOrEqualTo(44));
    expect(size.height, greaterThanOrEqualTo(44));
    expect(
      find.text('Scan the QR code on your other device, or enter its code.'),
      findsOneWidget,
    );
  });

  for (final form in DesignGoldenFormFactor.values) {
    testWidgets('entry row help matches platform ${form.name}', (tester) async {
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: form,
        tickerModeEnabled: true,
        overrides: [
          addCodeAvailabilityProvider.overrideWith((ref, _) async => true),
        ],
        home: const Scaffold(body: AddCodeEntryRow()),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          form.isDesktop
              ? 'Enter the code shown on that device'
              : 'Scan the QR code or enter the code from that device',
        ),
        findsOneWidget,
      );
    });
  }

  for (final originalTitle in ['deep-research', 'self-hosted endpoints']) {
    for (final wrapTitle in [false, true]) {
      testWidgets('page header preserves $originalTitle (wrap: $wrapTitle)', (
        tester,
      ) async {
        await pumpDesignGolden(
          tester,
          brightness: Brightness.light,
          formFactor: DesignGoldenFormFactor.mobile,
          home: SettingsScaffold(
            title: originalTitle,
            wrapTitle: wrapTitle,
            child: const SizedBox.shrink(),
          ),
        );
        final title = tester.widget<Text>(
          find.descendant(of: find.byType(AppBar), matching: find.byType(Text)),
        );
        expect(title.data, originalTitle);
        expect(title.semanticsLabel, originalTitle);
      });
    }
  }

  testWidgets('scanner has a centred static square aiming frame', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, _Camera());
    final frame = find.byKey(const ValueKey('add-code-scan-frame'));
    final preview = find.byType(MobileScanner);
    expect(frame, findsOneWidget);
    final frameRect = tester.getRect(frame);
    final previewRect = tester.getRect(preview);
    expect(frameRect.width, closeTo(previewRect.shortestSide * .7, .01));
    expect(frameRect.height, frameRect.width);
    expect(frameRect.center, previewRect.center);
    expect(tester.hasRunningAnimations, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.getRect(frame), frameRect);
    expect(find.text('Enter code instead'), findsOneWidget);
    expect(
      find.textContaining('No images are stored or sent.'),
      findsOneWidget,
    );
  });

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('scanner title fits 320px in $locale', (tester) async {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await open(tester, _Camera(), locale: locale);
      final title = find.descendant(
        of: find.byType(AppBar),
        matching: find.byType(Text),
      );
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: title, matching: find.byType(RichText)),
      );
      expect(paragraph.didExceedMaxLines, isFalse);
      final painter = TextPainter(
        text: paragraph.text,
        textDirection: paragraph.textDirection,
        textScaler: paragraph.textScaler,
      )..layout(maxWidth: paragraph.size.width);
      expect(painter.computeLineMetrics(), hasLength(1));
      painter.dispose();
      final text = tester.widget<Text>(title);
      if (locale.languageCode == 'en') expect(text.data, 'Scan code');
      if (locale.languageCode == 'ru') expect(text.data, 'Сканирование');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('valid QR returns canonical input once and closes camera', (
    tester,
  ) async {
    final camera = _Camera();
    final results = <String?>[];
    await open(tester, camera, result: results.add);
    expect(camera.starts, 1);
    camera.scan('ubc-add:1:k7f2_9qxd.m4pa 7rht');
    camera.scan('ubc-add:1:k7f2_9qxd.m4pa 7rht');
    await tester.pumpAndSettle();
    expect(results, ['K7F2-9QXD-M4PA-7RHT']);
    expect(camera.closed, isTrue);
    expect(logs.lines.join(), contains('state=accepted'));
    expect(logs.lines.join(), isNot(contains('k7f2')));
    expect(logs.lines.join(), isNot(contains('K7F2')));
  });

  for (final payload in ['private-canary', 'ubc-add:1:short']) {
    testWidgets('foreign/malformed QR stays open and logs outcome: $payload', (
      tester,
    ) async {
      final camera = _Camera();
      await open(tester, camera);
      camera.scan(payload);
      await tester.pumpAndSettle();
      expect(
        find.text('This is not an UnboundChat device code'),
        findsOneWidget,
      );
      expect(camera.closed, isFalse);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=api.add_code.degraded'),
            contains('state=foreign_or_malformed'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
      expect(logs.lines.join(), isNot(contains(payload)));
      camera.scan('ubc-add:1:K7F2-9QXD-M4PA-7RHT');
      await tester.pumpAndSettle();
      expect(find.byType(AddCodeScanner), findsNothing);
    });
  }

  for (final permanent in [false, true]) {
    testWidgets('denied camera explains manual fallback ($permanent)', (
      tester,
    ) async {
      final camera = _Camera(denied: true);
      var settingsOpened = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.marko.unboundchat/device_scanner'),
            (call) async {
              if (call.method == 'permanentlyDenied') return permanent;
              settingsOpened = true;
              return null;
            },
          );
      String? result;
      await open(tester, camera, result: (code) => result = code);
      expect(
        find.textContaining('Camera access is unavailable.'),
        findsOneWidget,
      );
      expect(
        find.text('Open settings'),
        permanent ? findsOneWidget : findsNothing,
      );
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=api.add_code.degraded'),
            contains('state=permission_denied'),
            contains('errorRuntimeType=ApplicationError'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
      if (permanent) {
        await tester.tap(find.text('Open settings'));
        await tester.pumpAndSettle();
        expect(settingsOpened, isTrue);
      }
      await tester.tap(find.text('Enter code instead'));
      await tester.pumpAndSettle();
      expect(result, '');
      expect(camera.closed, isTrue);
    });
  }

  testWidgets('torch is an accessible toggle and background pauses capture', (
    tester,
  ) async {
    final camera = _Camera();
    await open(tester, camera);
    await tester.tap(find.byTooltip('Toggle torch'));
    await tester.pumpAndSettle();
    expect(camera.value.torchState, TorchState.on);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(camera.stops, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(camera.starts, 2);
  });

  for (final operation in ['start', 'torch', 'capture']) {
    testWidgets(
      '$operation failure has visible fallback and safe diagnostics',
      (tester) async {
        final camera = _Camera(failure: operation);
        await open(tester, camera);
        if (operation == 'torch') {
          await tester.tap(find.byTooltip('Toggle torch'));
        } else if (operation == 'capture') {
          camera.captures.addError(StateError('private-canary'));
        }
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Camera access is unavailable.'),
          findsOneWidget,
        );
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=api.add_code.degraded'),
              contains('errorRuntimeType='),
              contains('errorCode=e2e_code_unavailable'),
            ),
          ),
        );
        expect(logs.lines.join(), isNot(contains('private-canary')));
        await tester.tap(find.text('Enter code instead'));
        await tester.pumpAndSettle();
        expect(camera.closed, isTrue);
      },
    );
  }
}
