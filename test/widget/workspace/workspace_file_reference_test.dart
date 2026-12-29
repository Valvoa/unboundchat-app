// SPDX-License-Identifier: MIT
import 'dart:async';
import '../../helpers/silent_error_log_capture.dart';
import 'dart:typed_data';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';
import 'package:unboundchat/features/workspace/presentation/screens/workspace_file_viewer_screen.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';
import 'package:unboundchat/services/file/image_saver_service.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _ImageSaver extends FileSaverService {
  Uint8List? saved;
  String? name;
  bool fail = false;
  Completer<String>? pending;
  String? sourcePath;

  @override
  Future<String> saveImage(String source, {String? customName}) async {
    sourcePath = source;
    return 'Downloads/UnboundChat/photo.png';
  }

  @override
  Future<String> saveImageBytes(
    Uint8List bytes, {
    required String fileName,
  }) async {
    if (fail) {
      throw ImageSaveException(
        'denied',
        type: FileSaveFailureType.permissionDenied,
      );
    }
    if (pending != null) return pending!.future;
    saved = bytes;
    name = fileName;
    return 'Gallery/UnboundChat';
  }
}

class _SavePicker extends FilePickerPlatform {
  Uint8List? bytesSent;
  String? name;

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
    bytesSent = bytes;
    name = fileName;
    return null;
  }
}

Future<void> _tapFileReference(WidgetTester tester, String label) async {
  final selectable = find.byType(EditableText);
  if (selectable.evaluate().isEmpty) {
    await tester.tapOnText(find.textRange.ofSubstring(label));
    return;
  }
  final state = tester.state<EditableTextState>(selectable.first);
  final start = state.widget.controller.text.indexOf(label);
  expect(start, isNonNegative);
  final box = state.renderEditable
      .getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: start + label.length),
      )
      .first
      .toRect();
  await tester.tapAt(state.renderEditable.localToGlobal(box.center));
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets('workspace image decoder fallback is logged', (tester) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final path = WorkspacePath.parse('/chat/private-canary.png');
    final store = FakeWorkspaceFileStore();
    await store.writeBytes(
      const WorkspaceScopeBinding(conversationId: 7),
      path,
      Uint8List.fromList([1, 2, 3]),
      mimeType: 'image/png',
      actor: WorkspaceActor.agent,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: workspaceOverrides(store),
        child: WorkspaceFileViewerScreen(file: WorkspaceLocation.chat(7, path)),
      ),
    );
    await tester.pumpAndSettle();
    for (final element in find.byType(Image).evaluate()) {
      final image = element.widget as Image;
      image.errorBuilder?.call(
        element,
        StateError('private-canary'),
        StackTrace.current,
      );
    }
    logs.expectFailure(
      event: 'ui.image_render.degraded',
      source: 'workspace_file_viewer_screen',
      code: 'image_render_failed',
    );
    expect(tester.takeException(), isNull);
  });

  for (final source in [
    'Created `/chat/expenses.csv` for you.',
    'Created /chat/expenses.csv for you.',
    'Open [expenses.csv](/chat/expenses.csv).',
    'Created `/chat/expenses.csv`.\n\n| Item | Total |\n| --- | --- |\n| Lunch | 12 |',
  ]) {
    testWidgets(
      'answer file reference opens a table with Save and Share: $source',
      (tester) async {
        final store = FakeWorkspaceFileStore()
          ..seed(
            const WorkspaceScopeBinding(conversationId: 7),
            '/chat/expenses.csv',
            'item,total\nLunch,12\n',
            mimeType: 'text/csv',
          );
        await tester.pumpWidget(
          createTestApp(
            overrides: workspaceOverrides(store),
            child: Scaffold(
              body: TextBubble(
                message: buildTestMessage(
                  conversationId: 7,
                  role: MessageRole.assistant,
                  content: source,
                ),
                isUser: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final label = source.contains('[expenses.csv]')
            ? 'expenses.csv'
            : '/chat/expenses.csv';
        await _tapFileReference(tester, label);
        await tester.pumpAndSettle();
        expect(find.byType(CsvTableView), findsOneWidget);
        expect(find.byTooltip('Save to device'), findsOneWidget);
        expect(find.byTooltip('Share'), findsOneWidget);
      },
    );
  }

  for (final desktop in [false, true]) {
    for (final fail in [false, true]) {
      testWidgets('workspace image Save calls saver and shows feedback '
          '(desktop=$desktop, fail=$fail)', (tester) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        final saver = _ImageSaver()..fail = fail;
        final bytes = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
          'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
        );
        final path = WorkspacePath.parse('/chat/images/picture.png');
        final store = FakeWorkspaceFileStore();
        await store.writeBytes(
          const WorkspaceScopeBinding(conversationId: 7),
          path,
          bytes,
          mimeType: 'image/png',
          actor: WorkspaceActor.agent,
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...workspaceOverrides(store),
              fileSaverServiceProvider.overrideWithValue(saver),
            ],
            child: WorkspaceFileViewerScreen(
              file: WorkspaceLocation.chat(7, path),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('Save to device'), findsOneWidget);
        expect(find.byTooltip('Share'), findsOneWidget);
        await tester.tap(find.byTooltip('Save to device'));
        await tester.pumpAndSettle();
        if (fail) {
          expect(find.text('Failed to save: Unknown error'), findsOneWidget);
        } else {
          expect(saver.saved, bytes);
          expect(saver.name, 'picture.png');
          expect(
            find.text('Image saved to Gallery/UnboundChat'),
            findsOneWidget,
          );
        }
      });
    }
  }

  testWidgets('unsupported file still offers Share and Save', (tester) async {
    final path = WorkspacePath.parse('/chat/archive.bin');
    final store = FakeWorkspaceFileStore();
    await store.writeBytes(
      const WorkspaceScopeBinding(conversationId: 7),
      path,
      Uint8List.fromList([0, 1, 2]),
      mimeType: 'application/octet-stream',
      actor: WorkspaceActor.agent,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: workspaceOverrides(store),
        child: WorkspaceFileViewerScreen(file: WorkspaceLocation.chat(7, path)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Share'), findsOneWidget);
    expect(find.byTooltip('Save to device'), findsOneWidget);
  });
  testWidgets('CSV Save sends the shown bytes to the picker; cancel is quiet', (
    tester,
  ) async {
    final previous = FilePickerPlatform.instance;
    final picker = _SavePicker();
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previous);
    const scope = WorkspaceScopeBinding(conversationId: 7);
    final path = WorkspacePath.parse('/chat/expenses.csv');
    final store = FakeWorkspaceFileStore()
      ..seed(
        scope,
        '/chat/expenses.csv',
        'item,total\nLunch,12\n',
        mimeType: 'text/csv',
      );
    await tester.pumpWidget(
      createTestApp(
        overrides: workspaceOverrides(store),
        child: WorkspaceFileViewerScreen(file: WorkspaceLocation.chat(7, path)),
      ),
    );
    await tester.pumpAndSettle();
    store.seed(
      scope,
      '/chat/expenses.csv',
      'item,total\nDinner,24\n',
      mimeType: 'text/csv',
    );
    await tester.tap(find.byTooltip('Save to device'));
    await tester.pumpAndSettle();
    expect(picker.name, 'expenses.csv');
    expect(String.fromCharCodes(picker.bytesSent!), 'item,total\nLunch,12\n');
    expect(find.text('File saved'), findsNothing);
  });
  testWidgets('the desktop image viewer uses the image saver', (tester) async {
    PlatformUI.debugIsDesktopOverride = true;
    final previous = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _SavePicker();
    addTearDown(() => FilePickerPlatform.instance = previous);
    final saver = _ImageSaver();
    await tester.pumpWidget(
      createTestApp(
        overrides: [fileSaverServiceProvider.overrideWithValue(saver)],
        child: const FullScreenImageViewer(
          imagePath: 'build/p161-files/photo.png',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Save to device'));
    await tester.pumpAndSettle();
    expect(saver.sourcePath, 'build/p161-files/photo.png');
    expect(
      find.text('Image saved to Downloads/UnboundChat/photo.png'),
      findsOneWidget,
    );
  });

  testWidgets('a timed-out Save stays blocked until the native save settles', (
    tester,
  ) async {
    final saver = _ImageSaver()..pending = Completer<String>();
    final store = FakeWorkspaceFileStore();
    final path = WorkspacePath.parse('/chat/image.png');
    await store.writeBytes(
      const WorkspaceScopeBinding(conversationId: 7),
      path,
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
        'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
      ),
      mimeType: 'image/png',
      actor: WorkspaceActor.agent,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...workspaceOverrides(store),
          fileSaverServiceProvider.overrideWithValue(saver),
        ],
        child: WorkspaceFileViewerScreen(file: WorkspaceLocation.chat(7, path)),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(WorkspaceFileViewerScreen)),
    )!;
    final save = find.byKey(const ValueKey('media-preview-save'));
    await tester.tap(save);
    await tester.pump(
      InteractionBudgets.longOperation + const Duration(milliseconds: 1),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(l10n.fileSaveUnconfirmed), findsOneWidget);
    expect(tester.widget<IconButton>(save).onPressed, isNull);
    saver.pending!.complete('Gallery/UnboundChat');
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(save).onPressed, isNotNull);
    expect(find.text(l10n.imageSavedTo('Gallery/UnboundChat')), findsNothing);
  });
}
