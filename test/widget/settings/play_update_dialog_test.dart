// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/fake_play_updates.dart';
import '../../helpers/update_manifest_adapter.dart';
import '../../helpers/test_app.dart';

class _Launch extends ConsumerWidget {
  const _Launch();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: TextButton(
      onPressed: () async {
        await ref.read(updateNotifierProvider.notifier).checkForUpdates();
        if (context.mounted) showUpdateDialog(context, ref);
      },
      child: const Text('Open'),
    ),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final width in [412.0, 1280.0]) {
      for (final closeDuringDownload in [false, true]) {
        testWidgets(
          'flexible then restart ${brightness.name} width=$width close=$closeDuringDownload',
          (tester) async {
            final semantics = tester.ensureSemantics();
            try {
              tester.view.physicalSize = Size(width, 892);
              tester.view.devicePixelRatio = 1;
              tester.platformDispatcher.textScaleFactorTestValue =
                  closeDuringDownload ? 1.6 : 1;
              tester.platformDispatcher.accessibilityFeaturesTestValue =
                  FakeAccessibilityFeatures(
                    disableAnimations: closeDuringDownload && width != 412,
                  );
              addTearDown(() {
                tester.view.resetPhysicalSize();
                tester.view.resetDevicePixelRatio();
                tester.platformDispatcher.clearTextScaleFactorTestValue();
                tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
              });
              PackageInfo.setMockInitialValues(
                appName: 'UnboundChat',
                packageName: 'com.marko.unboundchat',
                version: '1.0.0',
                buildNumber: '1',
                buildSignature: '',
                installerStore: 'com.android.vending',
              );
              final play = FakePlayUpdates();
              final service = AppUpdateService(
                dio: Dio()..httpClientAdapter = UpdateManifestAdapter(),
                playUpdates: play,
                isAndroid: () => true,
                isWindows: () => false,
                isDirectAndroid: () => false,
              );
              final download = Completer<PlayUpdateResult>();
              play.pendingDownload = download.future;
              await tester.pumpWidget(
                createTestApp(
                  theme: AppTheme.fromSeed(
                    AccentPresets.all[closeDuringDownload ? 5 : 0].color,
                    brightness,
                  ),
                  overrides: [
                    appUpdateServiceProvider.overrideWithValue(service),
                  ],
                  child: const _Launch(),
                ),
              );
              await tester.tap(find.text('Open'));
              await pumpFrames(tester);
              await tester.pumpAndSettle();
              await tester.tap(find.text('Download & Install'));
              await tester.pump();
              expect(play.flexibleStarts, 1);
              expect(play.immediateStarts, 0);
              expect(play.completions, 0);
              expect(find.text('Downloading...'), findsOneWidget);
              if (closeDuringDownload) {
                await tester.tap(find.text('Remind Me Later'));
                // Phones also cover completion during the closing transition.
                if (width == 412) {
                  await tester.pump();
                } else {
                  await pumpFrames(tester);
                }
              }
              download.complete(PlayUpdateResult.success);
              await pumpFrames(tester);
              await tester.pumpAndSettle();
              expect(find.text('Restart to update'), findsWidgets);
              expect(
                find.byType(AppDialog, skipOffstage: false),
                findsOneWidget,
              );
              expect(play.completions, 0);
              expect(
                find.byWidgetPredicate(
                  (widget) =>
                      widget is Semantics &&
                      widget.properties.liveRegion == true,
                ),
                findsWidgets,
              );
              if (Platform.environment['CAPTURE_PLAY_UPDATE_PREVIEWS'] == '1') {
                await tester.runAsync(() async {
                  final view = tester.binding.renderViews.first;
                  final layer = view.debugLayer! as OffsetLayer;
                  final image = await layer.toImage(view.paintBounds);
                  final bytes = await image.toByteData(
                    format: ui.ImageByteFormat.png,
                  );
                  image.dispose();
                  final file = File(
                    'build/p161-verification/preview_${brightness.name}_${width.toInt()}_$closeDuringDownload.png',
                  );
                  await file.parent.create(recursive: true);
                  await file.writeAsBytes(bytes!.buffer.asUint8List());
                });
              }
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              Focus.of(
                tester.element(find.text('Restart to update').last),
              ).requestFocus();
              await tester.pump();
              await tester.sendKeyEvent(LogicalKeyboardKey.enter);
              await tester.pump();
              expect(play.completions, 1);
              expect(tester.takeException(), isNull);
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump();
            } finally {
              semantics.dispose();
            }
          },
        );
      }
    }
  }
}
