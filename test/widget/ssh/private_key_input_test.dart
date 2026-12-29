// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:ui' show ViewFocusEvent, ViewFocusState, ViewFocusDirection;

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/ssh/presentation/ssh_targets_screen.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';
import '../../helpers/test_app.dart';

const pem =
    '-----BEGIN OPENSSH PRIVATE KEY-----\nQUJDRA==\n-----END OPENSSH PRIVATE KEY-----';

class _Picker extends FilePickerPlatform {
  FilePickerResult? result;
  Object? error;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async {
    expect(type, FileType.custom);
    expect(withData, isFalse);
    expect(withReadStream, isTrue);
    if (error case final failure?) throw failure;
    return result;
  }
}

void main() {
  test('PEM validation matches labels, checks base64, preserves body', () {
    expect(
      normalizeSshPrivateKey(' \r\n${pem.replaceAll('\n', '\r\n')}\r\n '),
      pem,
    );
    expect(isCompleteSshPrivateKey(pem), isTrue);
    for (final bad in [
      pem.replaceAll('END OPENSSH', 'END RSA'),
      pem.replaceAll('QUJDRA==', 'not base64!'),
      pem.replaceAll('\n', ''),
      pem.replaceAll('QUJDRA==', ''),
      '$pem\ntrailing',
    ]) {
      expect(isCompleteSshPrivateKey(bad), isFalse);
    }
  });

  for (final dark in [false, true]) {
    for (final width in [390.0, 1200.0]) {
      testWidgets('private key states dark=$dark width=$width scale=2', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 1800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        final error = ValueNotifier<String?>(null);
        addTearDown(error.dispose);
        final stateKey = GlobalKey<PrivateKeyFieldState>();
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            theme: dark ? AppTheme.dark : AppTheme.light,
            child: Scaffold(
              body: MediaQuery(
                data: MediaQueryData(
                  size: Size(width, 1800),
                  textScaler: const TextScaler.linear(2),
                ),
                child: ValueListenableBuilder<String?>(
                  valueListenable: error,
                  builder: (_, message, child) => PrivateKeyField(
                    errorText: message,
                    key: stateKey,
                    controller: controller,
                    onPaste: () => controller.text = pem,
                    onChooseFile: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.byType(TextField), findsNothing);
        await tester.tap(find.text('Paste key'));
        await tester.pump();
        expect(controller.text, pem);
        expect(find.text('Private key added'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);
        final semantics = tester.ensureSemantics();
        expect(
          find.bySemanticsLabel('Private key added, OpenSSH, 3 lines'),
          findsOneWidget,
        );
        semantics.dispose();
        await tester.tap(find.text('Show'));
        await tester.pump();
        final field = tester.widget<TextField>(find.byType(TextField));
        expect(field.minLines, 4);
        expect(field.maxLines, 12);
        expect(field.obscureText, isFalse);
        expect(field.enableIMEPersonalizedLearning, isFalse);
        expect(field.enableSuggestions, isFalse);
        expect(field.autocorrect, isFalse);
        await tester.enterText(find.byType(TextField), '$pem\n');
        expect(controller.text, '$pem\n');
        await tester.tap(find.text('Hide'));
        await tester.pump();
        expect(find.byType(TextField), findsNothing);
        await tester.tap(find.text('Show'));
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        expect(find.byType(TextField), findsNothing);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.tap(find.text('Show'));
        await tester.pump();
        stateKey.currentState!.didChangeViewFocus(
          ViewFocusEvent(
            viewId: tester.view.viewId,
            state: ViewFocusState.unfocused,
            direction: ViewFocusDirection.undefined,
          ),
        );
        await tester.pump();
        expect(find.byType(TextField), findsNothing);
        await tester.tap(find.text('Clear'));
        await tester.pump();
        expect(controller.text, isEmpty);
        expect(find.text('Paste key'), findsOneWidget);
        await tester.tap(find.text('Paste key'));
        error.value = 'Select a valid private key under 64 KB.';
        await tester.pump();
        expect(find.text(error.value!), findsOneWidget);
        await tester.tap(find.text('Show'));
        await tester.pump();
        expect(find.text(error.value!), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('SSH clipboard, picker cancellation and invalid save', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final picker = _Picker();
    final original = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = original);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: SshTargetsScreen(loadTargets: () async => []),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Add SSH target'));
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is KeyField && w.label == 'Private key'),
      findsNothing,
    );
    await tester.tap(find.text('Choose file'));
    await tester.pumpAndSettle();
    expect(find.text('Paste key'), findsOneWidget);
    expect(find.text('Select a valid private key under 64 KB.'), findsNothing);
    expect(logs.join('\n'), contains('agent.capability_execution.cancelled'));
    for (final badFile in [
      PlatformFile(name: 'large.pem', size: 65537, bytes: Uint8List(65537)),
      PlatformFile(
        name: 'stream.pem',
        size: 1,
        readStream: Stream.value(Uint8List(65537)),
      ),
      PlatformFile(name: 'bad.pem', size: 1, bytes: Uint8List.fromList([255])),
    ]) {
      logs.clear();
      picker.result = FilePickerResult([badFile]);
      await tester.tap(find.text('Choose file'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.text('Paste key'), findsOneWidget);
      expect(logs.join('\n'), contains('ui.guarded_action.failed'));
      expect(logs.join('\n'), isNot(contains('65537')));
    }
    picker.result = FilePickerResult([
      PlatformFile(
        name: 'key.pem',
        size: pem.length,
        readStream: Stream.value(utf8.encode(pem)),
      ),
    ]);
    await tester.tap(find.text('Choose file'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(find.text('Private key added'), findsOneWidget);
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.getData') return {'text': pem};
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.tap(find.text('Paste key'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    final edit = find.descendant(
      of: find.byType(PrivateKeyField),
      matching: find.byType(TextField),
    );
    expect(tester.widget<TextField>(edit).controller!.text, pem);
    await tester.enterText(edit, 'invalid');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(edit, findsNothing);
    expect(logs.join('\n'), contains('ui.guarded_action.failed'));
    expect(logs.join('\n'), isNot(contains('QUJDRA')));
    expect(
      find
          .descendant(
            of: find.byType(PrivateKeyField),
            matching: find.byType(Text),
          )
          .evaluate()
          .any((e) => (e.widget as Text).data?.contains('valid') ?? false),
      isTrue,
    );
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    logs.clear();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.getData') {
          throw PlatformException(code: 'clipboard_unavailable');
        }
        return null;
      },
    );
    await tester.tap(find.text('Paste key'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(logs.join('\n'), contains('ui.guarded_action.failed'));
    expect(logs.join('\n'), contains('errorRuntimeType=ApplicationError'));
  });
}
