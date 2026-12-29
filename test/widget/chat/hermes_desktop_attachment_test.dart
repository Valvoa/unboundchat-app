// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';

import '../../helpers/test_app.dart';

class _Interaction implements TrustedPlatformInteractionRunner {
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) =>
      action();
}

class _NativePicker extends FilePickerPlatform {
  FilePickerResult? result;
  VoidCallback? beforeReturn;
  Object? failure;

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
    beforeReturn?.call();
    if (failure case final error?) throw error;
    return result;
  }
}

class _Lease extends Fake implements HermesMediaReadLease {
  @override
  Future<void> close() async {}
}

class _Writer extends Fake implements HermesMediaWriteOperation {
  _Writer(this.intent);
  final HermesMediaStoreIntent intent;

  @override
  Future<HermesStoredMedia> write(Stream<List<int>> plaintext) async {
    await plaintext.drain<void>();
    return HermesStoredMedia(
      version: intent.version,
      direction: intent.direction,
      kind: intent.kind,
      mimeType: intent.mimeType,
      displayName: intent.displayName,
      state: HermesMediaAssetState.ready,
      size: intent.size,
      sha256: null,
      ciphertextSize: null,
      ciphertextSha256: null,
    );
  }

  @override
  Future<void> close() async {}
}

class _Vault extends Fake implements HermesMediaVaultPort {
  int writes = 0;

  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) => action('unused-hold');

  @override
  Future<HermesMediaWriteOperation> beginStore(
    HermesMediaStoreIntent intent,
  ) async {
    writes++;
    return _Writer(intent);
  }

  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async => _Lease();

  @override
  Future<void> collectUnused() async {}
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _NativePicker native;
  late _Vault vault;
  late HermesMediaPicker picker;
  late Directory root;
  late List<String> logs;
  late Completer<void> selectionSettled;
  late HermesChatAttachmentController attachments;
  var routeCurrent = true;

  setUp(() async {
    await initTestPreferences();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final original = FilePickerPlatform.instance;
    native = _NativePicker();
    FilePickerPlatform.instance = native;
    vault = _Vault();
    picker = HermesMediaPicker(
      files: FilePickerService(),
      vault: vault,
      platformInteractions: _Interaction(),
    );
    logs = [];
    attachments = HermesChatAttachmentController();
    routeCurrent = true;
    selectionSettled = Completer<void>();
    AppLogger.instance.installSessionSink((line) {
      logs.add(line);
      if (RegExp(
            r'event=ui\.hermes_attachment\.(ok|cancelled|failed|timed_out|blocked)',
          ).hasMatch(line) &&
          !selectionSettled.isCompleted) {
        selectionSettled.complete();
      }
    });
    // Keep synthetic file I/O within this lane's worktree.
    root = await Directory('build').createTemp('hermes-desktop-attachment-');
    addTearDown(() async {
      FilePickerPlatform.instance = original;
      debugDefaultTargetPlatformOverride = null;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      AppLogger.instance.clearSessionSink();
      await root.delete(recursive: true);
    });
  });

  Future<void> select({String extension = 'txt', int size = 3}) async {
    final file = File('${root.absolute.path}/private-selection.$extension');
    final handle = await file.open(mode: FileMode.writeOnly);
    await handle.writeFrom([1, 2, 3]);
    await handle.truncate(size);
    await handle.close();
    native.result = FilePickerResult([
      PlatformFile(
        path: file.path,
        name: 'private-selection.$extension',
        size: size,
      ),
    ]);
  }

  Future<void> showComposer(WidgetTester tester) => tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesChatDropTarget(
          controller: attachments,
          overlayBuilder: (_) =>
              const Positioned.fill(child: Text('Drop files here')),
          child: HermesChatInput(
            attachmentController: attachments,
            mediaPicker: picker,
            onSend: (_) async {},
            onSendMedia: (_, _) async {},
            isRouteCurrent: () =>
                routeCurrent &&
                binding.lifecycleState == AppLifecycleState.resumed,
          ),
        ),
      ),
    ),
  );

  List<MediaDraftTile> drafts(WidgetTester tester) =>
      tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts;

  Future<void> pickFile(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.tap(find.bySemanticsLabel('Attach file'));
      await selectionSettled.future.timeout(const Duration(seconds: 5));
    });
    await tester.pumpAndSettle();
  }

  Future<void> dropFile(WidgetTester tester) async {
    final path = native.result!.files.single.path!;
    final target = tester.widget<DropTarget>(find.byType(DropTarget));
    await tester.runAsync(() async {
      target.onDragDone!(
        DropDoneDetails(
          files: [DropItemFile(path)],
          localPosition: Offset.zero,
          globalPosition: Offset.zero,
        ),
      );
      await selectionSettled.future.timeout(const Duration(seconds: 5));
    });
    await tester.pumpAndSettle();
  }

  Future<void> closeComposer(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(logs.join(), isNot(contains('private-selection')));
    expect(logs.join(), isNot(contains(root.path)));
    debugDefaultTargetPlatformOverride = null;
  }

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    testWidgets('$platform media-capable + picks and stages a path-only file', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      await tester.runAsync(select);
      await showComposer(tester);
      await pickFile(tester);
      expect(drafts(tester), hasLength(1));
      expect(vault.writes, 1);
      expect(logs.join(), contains('event=ui.hermes_attachment.ok'));
      // The selection is logged even while its vault hold is still live.
      expect(logs.join(), contains('event=ui.hermes_chat_action.ok'));
      await closeComposer(tester);
    });

    testWidgets('$platform cancellation logs cancelled and keeps + available', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      await showComposer(tester);
      await pickFile(tester);
      expect(drafts(tester), isEmpty);
      expect(logs.join(), contains('event=ui.hermes_attachment.cancelled'));
      expect(logs.join(), contains('reason=user_cancelled'));
      expect(logs.join(), contains('event=ui.hermes_chat_action.cancelled'));
      expect(attachments.canDrop, isTrue);
      await closeComposer(tester);
    });

    testWidgets('$platform file drop uses the picker staging path', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      await tester.runAsync(select);
      await showComposer(tester);
      await dropFile(tester);
      expect(drafts(tester), hasLength(1));
      expect(vault.writes, 1);
      expect(logs.join(), contains('operation=drop'));
      expect(logs.join(), contains('event=ui.hermes_attachment.ok'));
      await closeComposer(tester);
    });
  }

  for (final timeout in [false, true]) {
    testWidgets(
      'picker ${timeout ? 'timeout' : 'failure'} logs a distinct outcome and existing error',
      (tester) async {
        native.failure = timeout
            ? TimeoutException('private picker detail')
            : StateError('private picker detail');
        await showComposer(tester);
        await pickFile(tester);
        expect(drafts(tester), isEmpty);
        expect(
          logs.join(),
          contains(
            timeout
                ? 'event=ui.hermes_attachment.timed_out'
                : 'event=ui.hermes_attachment.failed',
          ),
        );
        expect(logs.join(), contains('errorCode='));
        expect(
          find.text('The file could not be prepared. Try again.'),
          findsOneWidget,
        );
        expect(logs.join(), isNot(contains('private picker detail')));
        if (timeout) {
          expect(
            logs.join(),
            isNot(contains('event=ui.hermes_attachment.failed')),
          );
        }
        await closeComposer(tester);
      },
    );
  }

  testWidgets('a drop on an inactive route is refused without importing', (
    tester,
  ) async {
    await tester.runAsync(select);
    await showComposer(tester);
    routeCurrent = false;
    await dropFile(tester);
    expect(drafts(tester), isEmpty);
    expect(vault.writes, 0);
    expect(logs.join(), contains('reason=admission_closed'));
    await closeComposer(tester);
  });

  for (final drop in [false, true]) {
    testWidgets(
      'oversize ${drop ? 'drop' : 'pick'} shows existing skipped-files error',
      (tester) async {
        await tester.runAsync(() => select(size: hermesMediaMaximumBytes + 1));
        await showComposer(tester);
        if (drop) {
          await dropFile(tester);
        } else {
          await pickFile(tester);
        }
        expect(drafts(tester), isEmpty);
        expect(vault.writes, 0);
        expect(find.text('Some files were skipped.'), findsOneWidget);
        expect(logs.join(), contains('reason=size_limit'));
        expect(logs.join(), contains('event=ui.hermes_attachment.blocked'));
        await closeComposer(tester);
      },
    );
  }

  testWidgets(
    'unsupported bitmap drop is rejected with reason and existing feedback',
    (tester) async {
      await tester.runAsync(() => select(extension: 'bmp'));
      await showComposer(tester);
      await dropFile(tester);
      expect(drafts(tester), isEmpty);
      expect(vault.writes, 0);
      expect(find.text('Some files were skipped.'), findsOneWidget);
      expect(logs.join(), contains('reason=unsupported_metadata'));
      expect(logs.join(), contains('errorCode=attachment_metadata_invalid'));
      await closeComposer(tester);
    },
  );

  testWidgets(
    'Linux picker result before focus resumes is staged after resume',
    (tester) async {
      await tester.runAsync(select);
      native.beforeReturn = () =>
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await showComposer(tester);
      await tester.runAsync(() async {
        await tester.tap(find.bySemanticsLabel('Attach file'));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(vault.writes, 0);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await selectionSettled.future.timeout(const Duration(seconds: 5));
      });
      await tester.pumpAndSettle();
      final tray = tester.widget<MediaDraftTray>(find.byType(MediaDraftTray));
      expect(tray.drafts, hasLength(1));
      await closeComposer(tester);
    },
  );
}
