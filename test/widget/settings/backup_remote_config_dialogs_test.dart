// SPDX-License-Identifier: MIT
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_remote_config_dialogs.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/mock_settings_backup_controller.dart';
import '../../helpers/test_app.dart';

const _keyboard = 280.0;

typedef _Window = ({String name, Size size, double keyboard, double textScale});

const _windows = <_Window>[
  (name: '1280x720', size: Size(1280, 720), keyboard: 0, textScale: 1),
  (
    name: '360x640 with keyboard',
    size: Size(360, 640),
    keyboard: _keyboard,
    textScale: 1,
  ),
  (
    name: '360x640 with keyboard, text scale 2',
    size: Size(360, 640),
    keyboard: _keyboard,
    textScale: 2,
  ),
];

final _dialogs = <String, WidgetBuilder>{
  'S3': (_) => const S3ConfigDialog(),
  'network share': (_) => const NetworkShareConfigDialog(),
};

void main() {
  setUpAll(() {
    registerFallbackValue(
      const S3BackupConfig(endpoint: '', region: '', bucket: ''),
    );
    registerFallbackValue(
      const S3BackupCredentials(accessKeyId: '', secretAccessKey: ''),
    );
    registerFallbackValue(const NetworkShareBackupConfig(host: '', share: ''));
    registerFallbackValue(const NetworkShareCredentials());
    return loadDesignGoldenFonts();
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final MapEntry(key: name, value: builder) in _dialogs.entries) {
    for (final window in _windows) {
      testWidgets('$name: save succeeds at ${window.name}', (tester) async {
        final controller = MockSettingsBackupController();
        if (name == 'network share') {
          when(
            () => controller.testNetworkShareConfig(
              config: any(named: 'config'),
              credentials: any(named: 'credentials'),
              preserveExistingCredentials: any(
                named: 'preserveExistingCredentials',
              ),
            ),
          ).thenAnswer((_) async => AuthResult.success());
        } else {
          when(
            () => controller.testS3Config(
              config: any(named: 'config'),
              credentials: any(named: 'credentials'),
              preserveExistingCredentials: any(
                named: 'preserveExistingCredentials',
              ),
            ),
          ).thenAnswer((_) async => AuthResult.success());
        }
        await _open(tester, window, builder, controller: controller);
        final fields = find.byType(TextFormField);
        if (name == 'network share') {
          await tester.enterText(fields.at(1), r'\\server\share');
        } else {
          // Endpoint, bucket, access key ID and secret access key.
          for (final index in [1, 3, 4, 5]) {
            await tester.enterText(fields.at(index), 'https://s3.example.com');
          }
        }
        expect(
          tester
              .state<ScrollableState>(find.byType(Scrollable).first)
              .position
              .maxScrollExtent,
          greaterThan(0),
        );
        await tester.pumpAndSettle();
        await tester.drag(find.byType(OpenCornerBox), const Offset(0, -5000));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save destination').hitTestable());
        await tester.pumpAndSettle();
        expect(find.byType(OpenCornerBox), findsNothing);
      });
      testWidgets('$name: wheel and drag reach the buttons at ${window.name}', (
        tester,
      ) async {
        await _open(tester, window, builder);
        final cancel = find.text('Cancel');
        final position = tester
            .state<ScrollableState>(find.byType(Scrollable).first)
            .position;
        expect(position.maxScrollExtent, greaterThan(0));

        final center = tester.getCenter(find.byType(OpenCornerBox));
        final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(center);
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, 5000)));
        await tester.pumpAndSettle();
        _expectInsideWindow(tester, find.text('Save destination'), window);
        _expectInsideWindow(tester, cancel, window);

        await tester.dragFrom(center, const Offset(0, 5000));
        await tester.pumpAndSettle();
        expect(position.pixels, 0);
        await tester.dragFrom(center, const Offset(0, -5000));
        await tester.pumpAndSettle();
        await tester.tap(cancel.hitTestable());
        await tester.pumpAndSettle();
        expect(find.byType(OpenCornerBox), findsNothing);
      });

      testWidgets('$name: Tab scrolls to every stop at ${window.name}', (
        tester,
      ) async {
        await _open(tester, window, builder);
        final frame = tester.getRect(find.byType(OpenCornerBox));
        final save = find.text('Save destination');
        var reachedSave = false;
        for (var stop = 0; stop < 40 && !reachedSave; stop++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
          final focus = FocusManager.instance.primaryFocus!;
          expect(
            frame.contains(focus.rect.center),
            isTrue,
            reason: 'stop $stop is outside the dialog: ${focus.rect}',
          );
          reachedSave = focus.rect.contains(tester.getCenter(save));
        }
        expect(reachedSave, isTrue);
        _expectInsideWindow(tester, save, window);
      });
    }

    testWidgets('$name: a tall window shows everything without scrolling', (
      tester,
    ) async {
      await _open(tester, (
        name: 'tall',
        size: const Size(1280, 2000),
        keyboard: 0,
        textScale: 1,
      ), builder);
      expect(find.text('Save destination').hitTestable(), findsOneWidget);
      expect(tester.getSize(find.byType(OpenCornerBox)).height, lessThan(1500));
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      expect(position.maxScrollExtent, 0);
    });
  }
}

void _expectInsideWindow(WidgetTester tester, Finder finder, _Window window) {
  expect(finder.hitTestable(), findsOneWidget);
  final rect = tester.getRect(finder);
  expect(rect.top, greaterThanOrEqualTo(0));
  expect(rect.bottom, lessThanOrEqualTo(window.size.height - window.keyboard));
}

Future<void> _open(
  WidgetTester tester,
  _Window window,
  WidgetBuilder builder, {
  SettingsBackupController? controller,
}) async {
  PlatformUI.debugIsDesktopOverride = window.size.width > 600;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = window.size;
  tester.view.viewInsets = FakeViewPadding(bottom: window.keyboard);
  tester.platformDispatcher.textScaleFactorTestValue = window.textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        if (controller != null)
          settingsBackupControllerProvider.overrideWithValue(controller),
      ],
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () =>
              showAppDialog<Object>(context: context, builder: builder),
          child: const Text('Open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}
