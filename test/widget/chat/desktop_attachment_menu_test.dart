// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/desktop_attachment_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/features/chat/presentation/widgets/desktop_attachment_menu.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_bubble.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/file/download_destination_service.dart';
import 'package:unboundchat/services/file/download_location.dart';
import 'package:unboundchat/services/audio/audio_cue_service.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

import '../../helpers/test_app.dart';
import '../../helpers/service_failure_logs.dart';
import 'chat_image_preview_test.dart' show previewPng;

class _Vault extends Fake implements HermesMediaVaultPort {
  _Vault(this.bytes);
  final Uint8List bytes;
  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      bytes;
}

class _Picker extends Fake implements HermesMediaPickerPort {
  _Picker(this.save);
  final Future<String?> Function(bool prompt) save;
  int saves = 0;
  HermesMediaExportResult? outcome;
  Object? failure;
  @override
  bool get canSave => true;
  @override
  bool get canShare => true;
  @override
  bool get canExport => true;
  @override
  Future<HermesMediaExportResult> export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  }) async {
    expect(scope?.isClosed, false);
    expect(isCurrent(), true);
    saves++;
    if (failure != null) throw failure!;
    if (outcome != null) return outcome!;
    final path = await save(promptIfUnconfigured);
    if (path == null) return HermesMediaExportResult.cancelled;
    onSaved?.call(path);
    return HermesMediaExportResult.saved;
  }
}

/// Real attachment widgets; native destinations and clipboard are replaceable.
class DesktopAttachmentFixture {
  DesktopAttachmentFixture(this.tester);
  final WidgetTester tester;
  late Directory directory;
  late File source;
  late Uint8List bytes;
  late DownloadDestinationService downloads;
  late _Picker _picker;
  int dialogs = 0;
  int imageOpens = 0;
  Uint8List? copied;
  Uri? openedFolder;
  bool cancel = false;
  Object? clipboardFailure;
  bool folderAvailable = true;

  Future<void> initialize({bool configured = true, bool image = false}) async {
    bytes = (await tester.runAsync(() => previewPng(280, 210)))!;
    await tester.runAsync(() async {
      directory = await Directory('build').createTemp('rclick-');
      source = File(p.join(directory.path, 'source-private-sentinel'));
      await source.writeAsBytes(bytes);
    });
    addTearDown(() => directory.delete(recursive: true));
    downloads = DownloadDestinationService(
      platform: TargetPlatform.linux,
      location: () async => configured
          ? DownloadLocation(customPath: directory.absolute.path)
          : const DownloadLocation(),
      saveDialog: (name, bytes) async {
        dialogs++;
        expect(bytes, isNull);
        return cancel ? null : p.join(directory.absolute.path, name);
      },
    );
    _picker = _Picker(
      (prompt) => downloads.saveFile(
        source,
        name: image ? 'image.png' : 'project-report.pdf',
        promptIfUnconfigured: prompt,
      ),
    );
  }

  Widget host({
    required bool hermes,
    bool image = false,
    Locale locale = const Locale('en'),
    Brightness brightness = Brightness.light,
  }) {
    final asset = HermesStoredMedia(
      version: const HermesMediaAssetVersion(
        '22222222-2222-4222-8222-222222222222',
        1,
      ),
      direction: HermesMessageDirection.inbound,
      kind: image ? HermesMediaKind.image : HermesMediaKind.document,
      mimeType: image ? 'image/png' : 'application/pdf',
      displayName: image ? 'image.png' : 'project-report.pdf',
      state: HermesMediaAssetState.ready,
      size: bytes.length,
      sha256: null,
      ciphertextSize: null,
      ciphertextSha256: null,
    );
    return createTestApp(
      locale: locale,
      theme: brightness == Brightness.light ? AppTheme.light : AppTheme.dark,
      overrides: [
        audioCueServiceProvider.overrideWithValue(AudioCueService()),
        downloadDestinationServiceProvider.overrideWithValue(downloads),
        desktopImageClipboardWriterProvider.overrideWithValue((png) async {
          if (clipboardFailure != null) throw clipboardFailure!;
          copied = png;
        }),
        desktopFolderOpenerProvider.overrideWithValue((uri) async {
          openedFolder = uri;
          return folderAvailable;
        }),
        hermesMediaVaultProvider.overrideWithValue(_Vault(bytes)),
        hermesMediaPickerProvider.overrideWithValue(_picker),
        hermesMessageMediaProvider.overrideWith(
          (ref, id) => Stream.value(asset),
        ),
      ],
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: hermes
                ? const HermesMediaBubble(localMessageId: 7)
                : AttachmentsGrid(
                    isUser: false,
                    onTapImage: (_) => imageOpens++,
                    attachments: [
                      Attachment(
                        id: 1,
                        messageId: 1,
                        filePath: source.absolute.path,
                        fileName: asset.displayName,
                        type: image
                            ? AttachmentType.image
                            : AttachmentType.document,
                        fileSize: bytes.length,
                        mimeType: asset.mimeType,
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

Future<void> openDesktopAttachmentMenu(WidgetTester tester, String via) async {
  if (via == 'secondary') {
    await tester.tap(
      find.byType(DesktopAttachmentMenu),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
  } else {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    if (via == 'shift_f10') {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    } else {
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    }
  }
  await tester.pumpAndSettle();
}

Future<void> settleAttachmentAction(
  WidgetTester tester,
  bool Function() completed,
) async {
  for (var attempt = 0; attempt < 100 && !completed(); attempt++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  await tester.pumpAndSettle();
  expect(completed(), isTrue, reason: 'attachment action did not settle');
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final desktop in [false, true]) {
    testWidgets(
      'ordinary image semantics and pointer taps share callback desktop=$desktop',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        final semantics = tester.ensureSemantics();
        final fixture = DesktopAttachmentFixture(tester);
        await fixture.initialize(image: true);
        await tester.pumpWidget(fixture.host(hermes: false, image: true));
        await settleAttachmentAction(
          tester,
          () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );

        try {
          final image = find.bySemanticsLabel('image.png');
          final node = tester.getSemantics(image);
          expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          await tester.tap(image);
          expect(fixture.imageOpens, 1);

          node.owner!.performAction(node.id, SemanticsAction.tap);
          expect(fixture.imageOpens, 2);
        } finally {
          semantics.dispose();
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }

  for (final hermes in [false, true]) {
    for (final image in [false, true]) {
      for (final via in ['secondary', 'menu_key', 'shift_f10']) {
        testWidgets('$hermes $image opens with $via and correct items', (
          tester,
        ) async {
          final fixture = DesktopAttachmentFixture(tester);
          await fixture.initialize(image: image);
          await tester.pumpWidget(fixture.host(hermes: hermes, image: image));
          await settleAttachmentAction(
            tester,
            () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
          );
          final semantics = tester.ensureSemantics();
          await openDesktopAttachmentMenu(tester, via);
          expect(find.text('Save…'), findsOneWidget);
          expect(find.text('Open'), findsOneWidget);
          expect(
            find.text('Copy image'),
            image ? findsOneWidget : findsNothing,
          );
          expect(find.text('Share'), findsNothing);
          for (final label in ['Save…', if (image) 'Copy image', 'Open']) {
            final row = find
                .ancestor(of: find.text(label), matching: find.byType(InkWell))
                .first;
            expect(tester.getSize(row).height, greaterThanOrEqualTo(44));
            expect(
              tester.getSemantics(row).getSemanticsData().label,
              contains(label),
            );
          }
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(find.text('Save…'), findsNothing);
          semantics.dispose();
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
        });
      }
      for (final configured in [false, true]) {
        testWidgets(
          '$hermes $image save configured=$configured and folder action',
          (tester) async {
            final fixture = DesktopAttachmentFixture(tester);
            await fixture.initialize(configured: configured, image: image);
            await tester.pumpWidget(fixture.host(hermes: hermes, image: image));
            await settleAttachmentAction(
              tester,
              () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
            );
            await openDesktopAttachmentMenu(tester, 'secondary');
            await tester.runAsync(() async {
              await tester.tap(find.text('Save…'));
              await Future<void>.delayed(const Duration(milliseconds: 150));
            });
            await tester.pumpAndSettle();
            await settleAttachmentAction(
              tester,
              () => find.text('Show in folder').evaluate().isNotEmpty,
            );
            expect(fixture.dialogs, configured ? 0 : 1);
            expect(
              find.text('Saved to ${fixture.directory.absolute.path}'),
              findsOneWidget,
            );
            expect(find.text('Show in folder'), findsOneWidget);
            final saved = File(
              p.join(
                fixture.directory.absolute.path,
                image ? 'image.png' : 'project-report.pdf',
              ),
            );
            expect(await tester.runAsync(saved.readAsBytes), fixture.bytes);
            await tester.tap(find.text('Show in folder'));
            await tester.pumpAndSettle();
            expect(
              fixture.openedFolder,
              Uri.directory(fixture.directory.absolute.path),
            );
            await tester.pumpWidget(const SizedBox());
            await tester.pumpAndSettle();
          },
        );
      }
    }
    testWidgets('$hermes copies image through existing PNG clipboard path', (
      tester,
    ) async {
      final fixture = DesktopAttachmentFixture(tester);
      await fixture.initialize(image: true);
      await tester.pumpWidget(fixture.host(hermes: hermes, image: true));
      await settleAttachmentAction(
        tester,
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await openDesktopAttachmentMenu(tester, 'secondary');
      await tester.runAsync(() async {
        await tester.tap(find.text('Copy image'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      await settleAttachmentAction(tester, () => fixture.copied != null);
      expect(fixture.copied?.take(8).toList(), [
        137,
        80,
        78,
        71,
        13,
        10,
        26,
        10,
      ]);
      expect(find.text('Copied to clipboard'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
    testWidgets('$hermes menu Open reuses the existing image viewer', (
      tester,
    ) async {
      final fixture = DesktopAttachmentFixture(tester);
      await fixture.initialize(image: true);
      await tester.pumpWidget(fixture.host(hermes: hermes, image: true));
      await settleAttachmentAction(
        tester,
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await openDesktopAttachmentMenu(tester, 'secondary');
      expect(fixture.imageOpens, 0);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      if (hermes) {
        expect(find.byType(FullScreenImageView), findsOneWidget);
      } else {
        expect(fixture.imageOpens, 1);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
    testWidgets('$hermes cancelled save has no success notification', (
      tester,
    ) async {
      final fixture = DesktopAttachmentFixture(tester);
      await fixture.initialize(configured: false);
      fixture.cancel = true;
      await tester.pumpWidget(fixture.host(hermes: hermes));
      await tester.pumpAndSettle();
      await openDesktopAttachmentMenu(tester, 'secondary');
      await tester.runAsync(() async {
        await tester.tap(find.text('Save…'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      await settleAttachmentAction(tester, () => fixture.dialogs == 1);
      expect(fixture.dialogs, 1);
      expect(find.text('Show in folder'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
    testWidgets(
      '$hermes mobile ignores secondary and Menu, retains long press',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = false;
        final fixture = DesktopAttachmentFixture(tester);
        await fixture.initialize();
        await tester.pumpWidget(fixture.host(hermes: hermes));
        await tester.pumpAndSettle();
        await openDesktopAttachmentMenu(tester, 'secondary');
        await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
        await tester.pumpAndSettle();
        expect(find.text('Save…'), findsNothing);
        await tester.longPress(find.text('project-report.pdf'));
        await tester.pumpAndSettle();
        expect(find.text('Save to device'), findsOneWidget);
        expect(find.text('Share'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('clipboard deadline remains a distinct timed-out outcome', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final fixture = DesktopAttachmentFixture(tester);
    await fixture.initialize(image: true);
    fixture.clipboardFailure = TimeoutException('private-sentinel');
    await tester.pumpWidget(fixture.host(hermes: false, image: true));
    await settleAttachmentAction(
      tester,
      () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await openDesktopAttachmentMenu(tester, 'secondary');
    await tester.tap(find.text('Copy image'));
    await settleAttachmentAction(
      tester,
      () => find.text('Unknown error').evaluate().isNotEmpty,
    );
    expect(logs.join(), contains('chat.attachment_action.timed_out'));
    expect(logs.join(), isNot(contains('chat.attachment_action.failed')));
    expect(logs.join(), isNot(contains('private-sentinel')));
    expect(fixture.copied, isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final change in ['lock_aba', 'route']) {
    testWidgets('pending image copy loses admission after $change', (
      tester,
    ) async {
      final logs = captureServiceFailureLogs();
      final fixture = DesktopAttachmentFixture(tester);
      await fixture.initialize(image: true);
      final pending = Completer<Uint8List>();
      var locked = false;
      late StateSetter update;
      var writes = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            audioCueServiceProvider.overrideWithValue(AudioCueService()),
            desktopImageClipboardWriterProvider.overrideWithValue((png) async {
              writes++;
            }),
          ],
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return LockOverlay(
                  locked: locked,
                  lock: (_) => const ColoredBox(color: Colors.black),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: DesktopAttachmentMenu(
                      onSave: () async => null,
                      onOpen: (_) {},
                      readImage: () => pending.future,
                      child: const SizedBox(
                        width: 120,
                        height: 80,
                        child: Text('attachment'),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final navigator = Navigator.of(
        tester.element(find.byType(DesktopAttachmentMenu)),
      );
      await openDesktopAttachmentMenu(tester, 'secondary');
      await tester.tap(find.text('Copy image'));
      await tester.pumpAndSettle();
      expect(logs.join(), contains('operation=copy_image'));
      if (change == 'lock_aba') {
        update(() => locked = true);
        await tester.pump();
        update(() => locked = false);
        await tester.pump();
      } else {
        unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('covered')),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }
      pending.complete(fixture.bytes);
      await settleAttachmentAction(
        tester,
        () => logs.any(
          (line) => line.contains('chat.attachment_action.cancelled'),
        ),
      );
      expect(writes, 0);
      expect(logs.join(), isNot(contains('chat.attachment_action.failed')));
      expect(find.text('Copied to clipboard'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  for (final uncertain in [false, true]) {
    testWidgets('Hermes save uncertainty=$uncertain has failure evidence', (
      tester,
    ) async {
      final logs = captureServiceFailureLogs();
      final fixture = DesktopAttachmentFixture(tester);
      await fixture.initialize();
      if (uncertain) {
        fixture._picker.outcome = HermesMediaExportResult.unconfirmed;
      } else {
        fixture._picker.failure = const DesktopAttachmentSaveUnconfirmed();
      }
      await tester.pumpWidget(fixture.host(hermes: true));
      await tester.pumpAndSettle();
      await openDesktopAttachmentMenu(tester, 'secondary');
      await tester.tap(find.text('Save…'));
      final l10n = AppLocalizations.of(
        tester.element(find.byType(DesktopAttachmentMenu)),
      )!;
      await settleAttachmentAction(
        tester,
        () => find.text(l10n.fileSaveUnconfirmed).evaluate().isNotEmpty,
      );
      expect(logs.join(), contains('chat.attachment_action.failed'));
      expect(
        logs.join(),
        contains('errorCode=file_save_destination_outcome_unknown'),
      );
      expect(logs.join(), isNot(contains('chat.attachment_action.cancelled')));
      expect(find.text('Show in folder'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  for (final operation in ['save', 'copy_image', 'show_in_folder']) {
    testWidgets(
      '$operation failure logs content-free evidence and shows feedback',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final fixture = DesktopAttachmentFixture(tester);
        await fixture.initialize(image: operation == 'copy_image');
        fixture.clipboardFailure = StateError('private-sentinel');
        fixture.folderAvailable = operation != 'show_in_folder';
        if (operation == 'save') {
          await tester.runAsync(() => fixture.source.delete());
        }
        await tester.pumpWidget(
          fixture.host(hermes: false, image: operation == 'copy_image'),
        );
        await settleAttachmentAction(
          tester,
          () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await openDesktopAttachmentMenu(tester, 'secondary');
        await tester.runAsync(() async {
          await tester.tap(
            find.text(operation == 'copy_image' ? 'Copy image' : 'Save…'),
          );
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pumpAndSettle();
        await settleAttachmentAction(
          tester,
          () => find
              .text(
                operation == 'show_in_folder'
                    ? 'Show in folder'
                    : 'Unknown error',
              )
              .evaluate()
              .isNotEmpty,
        );
        if (operation == 'show_in_folder') {
          await tester.tap(find.text('Show in folder'));
          await tester.pumpAndSettle();
        }
        expect(logs.join(), contains('chat.attachment_action.started'));
        expect(logs.join(), contains('chat.attachment_action.failed'));
        expect(logs.join(), contains('errorCode='));
        expect(logs.join(), isNot(contains('private-sentinel')));
        expect(find.text('Unknown error'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }
}
