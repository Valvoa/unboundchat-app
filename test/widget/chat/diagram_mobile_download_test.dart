// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:file_picker/src/api/file_picker_types.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/service_failure_logs.dart';

class _Picker extends FilePickerPlatform {
  Object? failure;
  int calls = 0;
  Uint8List? saved;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    calls++;
    expect(fileName, endsWith('.svg'));
    saved = bytes;
    if (failure != null) throw failure!;
    return null;
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => root.path;
  @override
  Future<String?> getDownloadsPath() async => p.join(root.path, 'Downloads');
  @override
  Future<String?> getApplicationDocumentsPath() async =>
      p.join(root.path, 'Documents');
}

void main() {
  for (final fails in [false, true]) {
    testWidgets(
      'mobile diagram cleans staging after ${fails ? 'unknown save outcome' : 'cancel'}',
      (tester) async {
        expect(defaultTargetPlatform, TargetPlatform.android);
        await initTestPreferences();
        final root = Directory('build').createTempSync('diagram-mobile-');
        final previous = PathProviderPlatform.instance;
        final previousPicker = FilePickerPlatform.instance;
        final logs = captureServiceFailureLogs();
        final picker = _Picker()
          ..failure = fails
              ? const FileSystemException('refused', '', OSError('full', 28))
              : null;
        PathProviderPlatform.instance = _Paths(root);
        FilePickerPlatform.instance = picker;
        PlatformUI.debugIsDesktopOverride = false;
        AppDirectories.clearCache();
        addTearDown(() async {
          PathProviderPlatform.instance = previous;
          FilePickerPlatform.instance = previousPicker;
          PlatformUI.debugIsDesktopOverride = null;
          AppDirectories.clearCache();
          root.deleteSync(recursive: true);
        });
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Builder(
              builder: (context) => Scaffold(
                body: DiagramBlockWidget(
                  code:
                      '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>',
                  type: DiagramType.svg,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(DiagramBlockWidget)),
        )!;
        await tester.tap(find.byTooltip(l10n.diagramExport));
        for (var attempt = 0; attempt < 100; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
          if (picker.calls > 0 &&
              !root
                  .listSync(recursive: true)
                  .whereType<File>()
                  .any((file) => file.path.endsWith('.svg'))) {
            break;
          }
        }
        expect(picker.calls, 1);
        expect(String.fromCharCodes(picker.saved!), contains('<svg'));
        expect(Directory(p.join(root.path, 'Documents')).existsSync(), false);
        expect(Directory(p.join(root.path, 'Downloads')).existsSync(), false);
        expect(find.byType(SnackBar), fails ? findsOneWidget : findsNothing);
        expect(find.byType(MaterialBanner), findsNothing);
        if (fails) {
          expect(find.text(l10n.fileSaveUnconfirmed), findsOneWidget);
        }
        expect(
          root
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.svg')),
          isEmpty,
        );
        expect(
          logs.join(),
          contains(
            fails ? 'storage.download.degraded' : 'storage.download.cancelled',
          ),
        );
        if (fails) {
          expect(logs.join(), contains('chat.diagram_export.degraded'));
          expect(
            logs.join(),
            contains('errorCode=file_save_destination_outcome_unknown'),
          );
        }
        expect(logs.join(), isNot(contains('storage.download.ok')));
      },
    );
  }
}
