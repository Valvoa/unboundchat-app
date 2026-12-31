// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachment_preview.dart';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/features/chat/presentation/widgets/add_to_chat_sheet.dart';
import 'package:unboundchat/features/settings/presentation/screens/helper_models_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/providers/easter_eggs_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../helpers/test_app.dart';
import '../../helpers/voice_wav.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

const _testAttachmentOwner = ValueKey('synthetic-composer-acquisition-owner');

// Each fixture retires its database before the widget clock checks timers.
Future<void> Function(WidgetTester)? _closeDatabaseOwner;

void _testWidgets(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      final close = _closeDatabaseOwner;
      _closeDatabaseOwner = null;
      await close?.call(tester);
    }
  });
}

class _RestoredDraftNotifier extends DraftNotifier {
  @override
  Map<String?, String> build() => {null: 'unbound'};

  @override
  void updateDraft(String? conversationId, String text) {
    state = {...state, conversationId: text};
  }
}

class _PhotoPaths extends PathProviderPlatform {
  _PhotoPaths(this.path);
  final String path;
  @override
  Future<String> getTemporaryPath() async => path;
}

void main() {
  group('ChatInput', () {
    late AppDatabase db;
    late Directory tempDir;
    late AudioRecorderService audioRecorder;
    late List<Override> overrides;

    setUp(() async {
      await initTestPreferences(
        values: {'helper_transcription_enabled': false},
      );
      tempDir = await Directory.systemTemp.createTemp('chat_input_test_');
      audioRecorder = AudioRecorderService(
        recorder: _FakeAudioRecorderClient(),
        temporaryDirectoryProvider: () async => tempDir,
      );
      final result = createTestOverrides(
        models: [testModelClaude35, testModelOpenAI, testModelReasoning],
        audioRecorderService: audioRecorder,
      );
      db = result.db;
      _closeDatabaseOwner = (tester) async {
        await tester.runAsync(db.close);
      };
      overrides = <Override>[
        ...result.overrides,
        ...streamOverrides(),
        selectedModelKeyProvider.overrideWithBuild(
          (_, notifier) => testModelClaude35.uniqueKey,
        ),
      ];
    });

    tearDown(() async {
      audioRecorder.dispose();
      await db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    for (final mac in [false, true]) {
      _testWidgets(
        'only the platform paste chord imports attachments, mac=$mac',
        (tester) async {
          PlatformUI.debugIsMacOSOverride = mac;
          addTearDown(() => PlatformUI.debugIsMacOSOverride = null);
          var pastes = 0;
          await tester.pumpWidget(
            createTestApp(
              overrides: overrides,
              child: Scaffold(
                body: ChatInput(
                  attachmentOwner: _testAttachmentOwner,
                  onSend: (_, _, {onAccepted}) => true,
                  onPasteAttachments: () => pastes++,
                ),
              ),
            ),
          );
          await tester.tap(find.byType(TextField).first);
          await tester.pump();
          final modifier = mac
              ? LogicalKeyboardKey.metaLeft
              : LogicalKeyboardKey.controlLeft;
          final other = mac
              ? LogicalKeyboardKey.controlLeft
              : LogicalKeyboardKey.metaLeft;
          for (final keys in [
            [other],
            [modifier, other],
            [modifier, LogicalKeyboardKey.shiftLeft],
            [modifier, LogicalKeyboardKey.altLeft],
            [modifier],
          ]) {
            for (final key in keys) {
              await tester.sendKeyDownEvent(key);
            }
            await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
            for (final key in keys.reversed) {
              await tester.sendKeyUpEvent(key);
            }
            expect(pastes, keys.length == 1 && keys.single == modifier ? 1 : 0);
          }
        },
      );
    }

    _testWidgets('composer hugs the bottom in a bounded Align', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final input = tester.getRect(find.byType(ChatInput));
      expect(input.height, lessThan(250));
      expect(input.top, greaterThan(500));
      expect(
        tester.getSize(find.byType(ComposerCardFrame)).width,
        AppLayout.chatMeasure,
      );
    });

    _testWidgets(
      'attachment acquisition reaches only its originating composer',
      (tester) async {
        const first = ValueKey('synthetic-first-composer');
        const second = ValueKey('synthetic-second-composer');
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: Column(
                children: [
                  ChatInput(
                    key: first,
                    attachmentOwner: first,
                    onSend: (_, _, {onAccepted}) => true,
                  ),
                  ChatInput(
                    key: second,
                    attachmentOwner: second,
                    onSend: (_, _, {onAccepted}) => true,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        final container = ProviderScope.containerOf(
          tester.element(find.byKey(first)),
        );
        final firstFile = PickedAttachment(
          path: '${tempDir.path}/first.txt',
          name: 'first.txt',
          size: 4,
          mimeType: 'text/plain',
          type: AttachmentType.document,
        );
        final secondFile = PickedAttachment(
          path: '${tempDir.path}/second.txt',
          name: 'second.txt',
          size: 5,
          mimeType: 'text/plain',
          type: AttachmentType.document,
        );
        container.read(pendingPasteAttachmentsProvider(first).notifier).state =
            [firstFile];
        await tester.pump();
        final firstPreview = find.descendant(
          of: find.byKey(first),
          matching: find.byType(AttachmentPreview),
        );
        final secondPreview = find.descendant(
          of: find.byKey(second),
          matching: find.byType(AttachmentPreview),
        );
        expect(tester.widget<AttachmentPreview>(firstPreview).attachments, [
          firstFile,
        ]);
        expect(
          tester.widget<AttachmentPreview>(secondPreview).attachments,
          isEmpty,
        );
        container.read(pendingPasteAttachmentsProvider(second).notifier).state =
            [secondFile];
        await tester.pump();
        expect(tester.widget<AttachmentPreview>(firstPreview).attachments, [
          firstFile,
        ]);
        expect(tester.widget<AttachmentPreview>(secondPreview).attachments, [
          secondFile,
        ]);
      },
    );

    group('photos per message', () {
      PickedAttachment photo(String name, {int size = 4}) => PickedAttachment(
        path: '${tempDir.path}/$name.png',
        name: '$name.png',
        size: size,
        mimeType: 'image/png',
        type: AttachmentType.image,
      );
      PickedAttachment pdf(String name) => PickedAttachment(
        path: '${tempDir.path}/$name.pdf',
        name: '$name.pdf',
        size: 4,
        mimeType: 'application/pdf',
        type: AttachmentType.document,
      );

      Future<void> pumpComposer(
        WidgetTester tester, {
        FilePickerService? picker,
      }) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              if (picker != null)
                filePickerServiceProvider.overrideWithValue(picker),
            ],
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
              ),
            ),
          ),
        );
        await tester.pump();
      }

      // Paste and drop deliver through the composer's acquisition inbox.
      Future<void> paste(
        WidgetTester tester,
        List<PickedAttachment> attachments,
      ) async {
        ProviderScope.containerOf(tester.element(find.byType(ChatInput)))
                .read(
                  pendingPasteAttachmentsProvider(
                    _testAttachmentOwner,
                  ).notifier,
                )
                .state =
            attachments;
        await tester.pumpAndSettle();
      }

      List<PickedAttachment> strip(WidgetTester tester) => List.of(
        tester
            .widget<AttachmentPreview>(find.byType(AttachmentPreview))
            .attachments,
      );

      _testWidgets('six pasted photos keep the first four and say so', (
        tester,
      ) async {
        await pumpComposer(tester);
        final photos = [for (var i = 1; i <= 6; i++) photo('p$i')];
        await paste(tester, photos);
        expect(strip(tester), photos.take(4).toList());
        expect(
          find.text(
            "You can send up to 4 photos in one message. 2 photos weren't added.",
          ),
          findsOneWidget,
        );
      });

      _testWidgets('a fifth photo leaves four attached ones unchanged', (
        tester,
      ) async {
        await pumpComposer(tester);
        final photos = [for (var i = 1; i <= 4; i++) photo('p$i')];
        await paste(tester, photos);
        expect(find.textContaining("weren't added"), findsNothing);
        await paste(tester, [photo('p5')]);
        expect(strip(tester), photos);
        expect(find.textContaining("1 photo wasn't added."), findsOneWidget);
      });

      _testWidgets('documents are never counted or skipped by the limit', (
        tester,
      ) async {
        await pumpComposer(tester);
        final first = [photo('p1'), photo('p2'), photo('p3')];
        final docs = [pdf('d1'), pdf('d2')];
        await paste(tester, [...first, ...docs]);
        await paste(tester, [photo('p4'), photo('p5'), photo('p6')]);
        expect(strip(tester), [...first, ...docs, photo('p4')]);
        expect(find.textContaining("2 photos weren't added."), findsOneWidget);
      });

      _testWidgets('documents after skipped photos in one batch survive', (
        tester,
      ) async {
        await pumpComposer(tester);
        final photos = [for (var i = 1; i <= 6; i++) photo('p$i')];
        final docs = [pdf('d1'), pdf('d2')];
        await paste(tester, [...photos, ...docs]);
        expect(strip(tester), [...photos.take(4), ...docs]);
        expect(find.textContaining("2 photos weren't added."), findsOneWidget);
      });

      _testWidgets('removing an Android photo deletes only its draft copy', (
        tester,
      ) async {
        final paths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _PhotoPaths(tempDir.path);
        AppDirectories.clearCache();
        addTearDown(() {
          PathProviderPlatform.instance = paths;
          AppDirectories.clearCache();
        });
        final original = File('${tempDir.path}/scaled_photo.png');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/image_picker'),
          (_) async => original.path,
        );
        final picker = FilePickerService();
        final picked = (await tester.runAsync(() async {
          await original.writeAsBytes(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aN1sAAAAASUVORK5CYII=',
            ),
          );
          return picker.pickImage(ImageSource.gallery);
        }))!;
        expect(picked.path, isNot(original.path));
        await pumpComposer(tester, picker: picker);
        await paste(tester, [picked]);
        final preview = tester.widget<AttachmentPreview>(
          find.byType(AttachmentPreview),
        );
        await tester.runAsync(() async {
          preview.onRemove(picked);
          final copy = File(picked.path);
          for (var i = 0; i < 50 && await copy.exists(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(await copy.exists(), isFalse);
          expect(await original.exists(), isTrue);
        });
      });

      _testWidgets('a removed photo frees its slot', (tester) async {
        await pumpComposer(tester);
        final photos = [for (var i = 1; i <= 4; i++) photo('p$i')];
        await paste(tester, photos);
        tester
            .widget<AttachmentPreview>(find.byType(AttachmentPreview))
            .onRemove(photos[1]);
        await tester.pump();
        await paste(tester, [photo('p5')]);
        expect(strip(tester), [photos[0], photos[2], photos[3], photo('p5')]);
        expect(find.textContaining("wasn't added"), findsNothing);
      });

      _testWidgets('an oversized photo takes no slot and its error stays', (
        tester,
      ) async {
        await pumpComposer(tester);
        final big = photo('big', size: FilePickerService.maxImageSize + 1);
        final photos = [for (var i = 1; i <= 5; i++) photo('p$i')];
        await paste(tester, [big, ...photos]);
        expect(strip(tester), photos.take(4).toList());
        // One banner carries both: a later toast would clear the size error.
        final banner = find.textContaining('big.png: File exceeds');
        expect(banner, findsOneWidget);
        expect(
          tester.widget<Text>(banner).data,
          endsWith(
            "\nYou can send up to 4 photos in one message. "
            "1 photo wasn't added.",
          ),
        );
      });

      _testWidgets('the gallery picker keeps the first four photos', (
        tester,
      ) async {
        final photos = [for (var i = 1; i <= 6; i++) photo('p$i')];
        await pumpComposer(
          tester,
          picker: _AcquisitionFilePicker(photos.first)..gallery = photos,
        );
        await tester.tap(find.byIcon(AppIcons.add));
        await tester.pumpAndSettle();
        final sheet = tester.widget<AddToChatSheet>(
          find.byType(AddToChatSheet),
        );
        Navigator.of(tester.element(find.byType(AddToChatSheet))).pop();
        await tester.pumpAndSettle();
        sheet.onPickImage();
        await tester.pumpAndSettle();
        expect(strip(tester), photos.take(4).toList());
        expect(find.textContaining("2 photos weren't added."), findsOneWidget);
      });
    });

    group('refused files', () {
      PickedAttachment file(
        String name,
        String mimeType,
        AttachmentType type,
      ) => PickedAttachment(
        path: '${tempDir.path}/$name',
        name: name,
        size: 4,
        mimeType: mimeType,
        type: type,
      );
      PickedAttachment photo(String name) =>
          file('$name.png', 'image/png', AttachmentType.image);
      PickedAttachment pdf(String name) =>
          file('$name.pdf', 'application/pdf', AttachmentType.document);
      const bigPdf = AttachmentRejection(
        name: 'big.pdf',
        reason: AttachmentRejectionReason.tooLarge,
        maxBytes: FilePickerService.maxDocumentSize,
      );
      const xlsx = AttachmentRejection(
        name: 'report.xlsx',
        reason: AttachmentRejectionReason.unsupportedType,
      );

      Future<void> pumpComposer(
        WidgetTester tester, {
        FilePickerService? picker,
      }) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              if (picker != null)
                filePickerServiceProvider.overrideWithValue(picker),
            ],
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
              ),
            ),
          ),
        );
        await tester.pump();
      }

      Future<void> pickFilesFromSheet(WidgetTester tester) async {
        await tester.tap(find.byIcon(AppIcons.add));
        await tester.pumpAndSettle();
        final sheet = tester.widget<AddToChatSheet>(
          find.byType(AddToChatSheet),
        );
        Navigator.of(tester.element(find.byType(AddToChatSheet))).pop();
        await tester.pumpAndSettle();
        sheet.onPickDocument();
        await tester.pumpAndSettle();
      }

      // Drop and paste deliver one round through the acquisition inbox.
      Future<void> drop(
        WidgetTester tester,
        List<PickedAttachment> attachments,
        List<AttachmentRejection> rejections,
      ) async {
        ProviderScope.containerOf(tester.element(find.byType(ChatInput)))
            .read(
              pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier,
            )
            .deliver(attachments, rejections);
        await tester.pumpAndSettle();
      }

      List<PickedAttachment> strip(WidgetTester tester) => List.of(
        tester
            .widget<AttachmentPreview>(find.byType(AttachmentPreview))
            .attachments,
      );

      _testWidgets('a file picked over the size limit is named', (
        tester,
      ) async {
        await pumpComposer(
          tester,
          picker: _AcquisitionFilePicker(pdf('unused'))
            ..cancel = true
            ..refusals = [bigPdf],
        );
        await pickFilesFromSheet(tester);
        expect(find.text('big.pdf: larger than 25 MB'), findsOneWidget);
      });

      _testWidgets('an accepted file stays beside a single refusal line', (
        tester,
      ) async {
        final ok = pdf('ok');
        await pumpComposer(
          tester,
          picker: _AcquisitionFilePicker(ok)..refusals = [bigPdf],
        );
        await pickFilesFromSheet(tester);
        expect(strip(tester), [ok]);
        expect(find.text('big.pdf: larger than 25 MB'), findsOneWidget);
        expect(
          find.textContaining('Some files could not be added'),
          findsNothing,
        );
      });

      _testWidgets('two dropped refusals share one notice', (tester) async {
        await pumpComposer(tester);
        await drop(tester, [], [xlsx, bigPdf]);
        expect(
          find.text(
            'Some files could not be added:\n'
            'report.xlsx: file type not supported\n'
            'big.pdf: larger than 25 MB',
          ),
          findsOneWidget,
        );
      });

      _testWidgets('a refusal and the photo limit stay visible together', (
        tester,
      ) async {
        await pumpComposer(tester);
        final photos = [for (var i = 1; i <= 6; i++) photo('p$i')];
        final trailing = pdf('trailing');
        await drop(tester, [...photos, trailing], [xlsx]);
        expect(strip(tester), [...photos.take(4), trailing]);
        expect(
          find.text(
            'report.xlsx: file type not supported\n'
            "You can send up to 4 photos in one message. 2 photos weren't added.",
          ),
          findsOneWidget,
        );
      });
    });

    _testWidgets(
      'typing the word finds the egg once; moving the caret does not replay it',
      (tester) async {
        var now = DateTime(2026, 9, 28);
        final host = GlobalKey<PixelFxHostState>();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              isAppLockedProvider.overrideWithValue(false),
              eggClockProvider.overrideWithValue(() => now),
            ],
            child: PixelFxHost(
              key: host,
              child: Scaffold(
                body: ChatInput(
                  attachmentOwner: _testAttachmentOwner,
                  onSend: (_, _, {onAccepted}) => true,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
        await tester.enterText(field, 'unbound');
        await tester.pump();
        final container = ProviderScope.containerOf(tester.element(field));
        expect(container.read(easterEggsProvider), contains(EggId.word));
        expect(host.currentState!.debugParticleCount, 80);
        now = now.add(const Duration(seconds: 4));
        await tester.pump(const Duration(seconds: 4));
        final controller = tester.widget<TextField>(field).controller!;
        controller.selection = const TextSelection.collapsed(offset: 0);
        await tester.pump();
        expect(host.currentState!.debugParticleCount, 0);
      },
    );

    _testWidgets('restoring an unbound draft does not find the word egg', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            isAppLockedProvider.overrideWithValue(false),
            draftProvider.overrideWith(_RestoredDraftNotifier.new),
          ],
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) => true,
            ),
          ),
        ),
      );
      await tester.pump();
      final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      expect(tester.widget<TextField>(field).controller!.text, 'unbound');
      final container = ProviderScope.containerOf(tester.element(field));
      expect(container.read(easterEggsProvider), isNot(contains(EggId.word)));
    });

    for (final source in ['photos', 'camera', 'files']) {
      for (final outcome in [
        'permission',
        'unavailable',
        'failure',
        'cancel',
      ]) {
        _testWidgets('attachment acquisition $source $outcome preserves draft', (
          tester,
        ) async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final attachment = PickedAttachment(
            path: '${tempDir.path}/draft.txt',
            name: 'draft.txt',
            size: 4,
            mimeType: 'text/plain',
            type: AttachmentType.document,
          );
          final picker = _AcquisitionFilePicker(attachment);
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...overrides,
                filePickerServiceProvider.overrideWithValue(picker),
              ],
              child: Scaffold(
                body: ChatInput(
                  attachmentOwner: _testAttachmentOwner,
                  onSend: (_, _, {onAccepted}) => true,
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.enterText(
            find.byType(TextField).first,
            'retained draft',
          );
          await tester.tap(find.byIcon(AppIcons.add));
          await tester.pumpAndSettle();
          final sheet = tester.widget<AddToChatSheet>(
            find.byType(AddToChatSheet),
          );
          Navigator.of(tester.element(find.byType(AddToChatSheet))).pop();
          await tester.pumpAndSettle();
          sheet.onPickDocument();
          await tester.pumpAndSettle();
          expect(find.text('TXT'), findsOneWidget);
          logs.clear();
          picker.failure = switch (outcome) {
            'permission' => PlatformException(code: 'permission_denied'),
            'unavailable' => PlatformException(code: 'no_available_camera'),
            'failure' => StateError('synthetic acquisition failure'),
            _ => null,
          };
          picker.cancel = outcome == 'cancel';
          switch (source) {
            case 'photos':
              sheet.onPickImage();
            case 'camera':
              sheet.onTakePhoto();
            case 'files':
              sheet.onPickDocument();
          }
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('TXT'), findsOneWidget);
          expect(
            tester
                .widget<TextField>(find.byType(TextField).first)
                .controller!
                .text,
            'retained draft',
          );
          if (outcome == 'cancel') {
            expect(
              logs,
              contains(contains('event=chat.attachment_action.cancelled')),
            );
            expect(
              find.text(
                'Allow access in your device settings, then try adding the attachment again.',
              ),
              findsNothing,
            );
            expect(find.text('Wait a moment and try again.'), findsNothing);
          } else {
            expect(
              logs,
              contains(
                allOf(
                  contains('event=chat.attachment_action.failed'),
                  contains(
                    'state=${switch (outcome) {
                      'permission' => 'permission_denied',
                      'unavailable' => 'camera_unavailable',
                      _ => 'picker_failed',
                    }}',
                  ),
                  contains(
                    outcome == 'failure'
                        ? 'errorCode=operation_invalid_state'
                        : 'errorCode=operation_file_system_failed',
                  ),
                  contains('errorType='),
                ),
              ),
            );
            expect(
              find.text(switch (outcome) {
                'permission' =>
                  'Allow access in your device settings, then try adding the attachment again.',
                'unavailable' => 'No camera available on this device',
                _ => 'Wait a moment and try again.',
              }),
              findsOneWidget,
            );
          }
        });
      }
    }

    for (final accepted in [false, true]) {
      _testWidgets('ordinary draft waits for acceptance: $accepted', (
        tester,
      ) async {
        final admission = Completer<bool>();
        var sends = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) {
                  sends++;
                  return admission.future;
                },
              ),
            ),
          ),
        );
        await tester.pump();
        final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
        await tester.enterText(field, 'Keep my draft');
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
        );
        await tester.pump();
        expect(
          tester.widget<TextField>(field).controller!.text,
          'Keep my draft',
        );
        expect(sends, 1);
        admission.complete(accepted);
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(field).controller!.text,
          accepted ? '' : 'Keep my draft',
        );
        final container = ProviderScope.containerOf(tester.element(field));
        expect(
          container.read(draftProvider.notifier).getDraft(null),
          accepted ? '' : 'Keep my draft',
        );
      });
    }

    _testWidgets('edits during ordinary admission survive acceptance', (
      tester,
    ) async {
      final admission = Completer<bool>();
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) => admission.future,
            ),
          ),
        ),
      );
      await tester.pump();
      final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      await tester.enterText(field, 'First message');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pump();
      await tester.enterText(field, 'Next draft');
      admission.complete(true);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, 'Next draft');
      final container = ProviderScope.containerOf(tester.element(field));
      expect(
        container.read(draftProvider.notifier).getDraft(null),
        'Next draft',
      );
    });

    _testWidgets('ordinary send error preserves draft and permits retry', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var attempts = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) async {
                attempts++;
                if (attempts == 1) {
                  throw StateError('synthetic admission failure');
                }
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pump();
      final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      await tester.enterText(field, 'Retry me');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, 'Retry me');
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      final failure = logs.singleWhere(
        (line) => line.contains('event=chat.send_message.failed'),
      );
      expect(failure, contains('reason=invalid_state'));
      expect(failure, contains('errorCode=operation_invalid_state'));
      expect(failure, contains('elapsedMs='));
      expect(failure, isNot(contains('synthetic admission failure')));

      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    });

    for (final accepted in [false, true]) {
      _testWidgets('ordinary attachment retained until accepted: $accepted', (
        tester,
      ) async {
        final admission = Completer<bool>();
        final attachment = PickedAttachment(
          path: '${tempDir.path}/draft.txt',
          name: 'draft.txt',
          size: 4,
          mimeType: 'text/plain',
          type: AttachmentType.document,
        );
        final picker = _DraftFilePicker(attachment);
        List<PickedAttachment>? sent;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              filePickerServiceProvider.overrideWithValue(picker),
            ],
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, files, {onAccepted}) {
                  sent = files;
                  return admission.future;
                },
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byIcon(AppIcons.add));
        await tester.pumpAndSettle();
        final sheet = tester.widget<AddToChatSheet>(
          find.byType(AddToChatSheet),
        );
        Navigator.of(tester.element(find.byType(AddToChatSheet))).pop();
        await tester.pumpAndSettle();
        sheet.onPickDocument();
        await tester.pumpAndSettle();
        expect(find.text('TXT'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
        );
        await tester.pump();
        expect(sent, [attachment]);
        expect(find.text('TXT'), findsOneWidget);
        if (accepted) {
          picker.attachment = PickedAttachment(
            path: '${tempDir.path}/next.pdf',
            name: 'next.pdf',
            size: 4,
            mimeType: 'application/pdf',
            type: AttachmentType.document,
          );
          sheet.onPickDocument();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          expect(find.text('PDF'), findsOneWidget);
        }
        admission.complete(accepted);
        await tester.pumpAndSettle();
        expect(find.text('TXT'), accepted ? findsNothing : findsOneWidget);
        if (accepted) expect(find.text('PDF'), findsOneWidget);
      });
    }

    for (final rekey in [false, true]) {
      _testWidgets(
        'accepted send clears old draft after conversation change: rekey=$rekey',
        (tester) async {
          final admission = Completer<bool>();
          late StateSetter change;
          var conversationId = 0;
          await tester.pumpWidget(
            createTestApp(
              overrides: overrides,
              child: StatefulBuilder(
                builder: (_, setState) {
                  change = setState;
                  return Scaffold(
                    body: ChatInput(
                      attachmentOwner: _testAttachmentOwner,
                      key: rekey ? ValueKey(conversationId) : null,
                      conversationId: conversationId == 0
                          ? null
                          : conversationId,
                      onSend: (_, _, {onAccepted}) => admission.future,
                    ),
                  );
                },
              ),
            ),
          );
          await tester.pump();
          final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
          await tester.enterText(field, 'Submitted');
          await tester.pump();
          final container = ProviderScope.containerOf(tester.element(field));
          await tester.tap(
            find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
          );
          await tester.pump();
          change(() => conversationId = 42);
          await tester.pump();
          await tester.enterText(field, 'New conversation draft');
          admission.complete(true);
          await tester.pumpAndSettle();
          expect(
            container.read(draftProvider.notifier).getDraft(null),
            isEmpty,
          );
          expect(
            container.read(draftProvider.notifier).getDraft('42'),
            'New conversation draft',
          );
          expect(
            tester.widget<TextField>(field).controller!.text,
            'New conversation draft',
          );
        },
      );
    }

    _testWidgets(
      'accepted first send clears draft before composer replacement',
      (tester) async {
        final admission = Completer<bool>();
        void Function(int)? acceptedHandoff;
        late StateSetter change;
        var conversationId = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: StatefulBuilder(
              builder: (_, setState) {
                change = setState;
                return Scaffold(
                  body: ChatInput(
                    attachmentOwner: _testAttachmentOwner,
                    conversationId: conversationId == 0 ? null : conversationId,
                    onSend: (_, _, {onAccepted}) {
                      acceptedHandoff = onAccepted;
                      return admission.future;
                    },
                  ),
                );
              },
            ),
          ),
        );
        await tester.pump();
        final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
        await tester.enterText(field, 'Sent once');
        await tester.pump();
        final container = ProviderScope.containerOf(tester.element(field));
        container
            .read(
              pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier,
            )
            .state = [
          PickedAttachment(
            path: '${tempDir.path}/sent.png',
            name: 'sent.png',
            size: 4,
            mimeType: 'image/png',
            type: AttachmentType.image,
          ),
        ];
        await tester.pump();
        expect(find.byType(AttachmentPreview), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
        );
        await tester.pump();
        change(() => conversationId = 42);
        await tester.pump();
        acceptedHandoff!(42);
        admission.complete(true);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        expect(
          tester
              .widget<AttachmentPreview>(find.byType(AttachmentPreview))
              .attachments,
          isEmpty,
        );
        final notifier = ProviderScope.containerOf(
          tester.element(field),
        ).read(draftProvider.notifier);
        expect(notifier.getDraft(null), isEmpty);
        expect(notifier.getDraft('42'), isEmpty);
      },
    );

    _testWidgets('new same-text draft survives old acceptance token', (
      tester,
    ) async {
      final admission = Completer<bool>();
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) => admission.future,
            ),
          ),
        ),
      );
      await tester.pump();
      final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      final notifier = ProviderScope.containerOf(
        tester.element(field),
      ).read(draftProvider.notifier);
      await tester.enterText(field, 'Same');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pump();
      await tester.enterText(field, 'Changed');
      await tester.enterText(field, 'Same');
      admission.complete(true);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, 'Same');
      expect(notifier.getDraft(null), 'Same');
    });

    _testWidgets('accepted send is cleared even when draft cleanup fails', (
      tester,
    ) async {
      var sends = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            draftProvider.overrideWith(_FailingDraftNotifier.new),
          ],
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) {
                sends++;
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pump();
      final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      await tester.enterText(field, 'Already accepted');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pumpAndSettle();
      expect(sends, 1);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      final l10n = AppLocalizations.of(tester.element(field))!;
      expect(find.text(l10n.failedToSend), findsNothing);
      expect(tester.takeException(), isNull);
    });

    _testWidgets('disabled mic setup action survives input unmount', (
      tester,
    ) async {
      late void Function(bool visible) setInputVisible;
      var inputVisible = true;

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: StatefulBuilder(
            builder: (context, setState) {
              setInputVisible = (visible) {
                setState(() => inputVisible = visible);
              };

              return Scaffold(
                body: inputVisible
                    ? ChatInput(
                        attachmentOwner: _testAttachmentOwner,
                        onSend: (_, _, {onAccepted}) => true,
                        onSendAudio: (_, _, {onAccepted}) async => true,
                      )
                    : const SizedBox.shrink(),
              );
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final l10n = AppLocalizations.of(tester.element(find.byType(ChatInput)))!;
      await tester.tap(find.byIcon(AppIcons.micNone));
      await tester.pump();

      expect(find.text(l10n.audioTranscriptionNotAvailable), findsOneWidget);
      expect(find.text(l10n.setUp), findsOneWidget);

      setInputVisible(false);
      await tester.pump();

      expect(find.byType(ChatInput), findsNothing);

      final setupAction = tester.widget<TextButton>(
        find.widgetWithText(TextButton, l10n.setUp),
      );
      setupAction.onPressed!();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(tester.takeException(), isNull);
      expect(find.byType(HelperModelsScreen), findsOneWidget);
    });

    _testWidgets('staged attachment remove has a full touch target', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final attachment = PickedAttachment(
        path: '${tempDir.path}/invoice.pdf',
        name: 'invoice.pdf',
        size: 64,
        mimeType: 'application/pdf',
        type: AttachmentType.document,
      );
      var removed = false;
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: AttachmentPreview(
              attachments: [attachment],
              onRemove: (_) => removed = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final remove = find.byKey(
        ValueKey('attachment-remove-${attachment.path}'),
      );
      expect(tester.getSize(remove), const Size(44, 44));
      expect(
        tester.getSemantics(remove).label,
        contains('Cancel: invoice.pdf'),
      );
      await tester.tap(remove);
      expect(removed, isTrue);
      semantics.dispose();
    });

    _testWidgets('T9 audio handoff sends caption and keeps newer files', (
      tester,
    ) async {
      final pending = Completer<bool>();
      final nextAdmission = Completer<bool>();
      void Function(int)? handoff;
      var sends = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSendAudio: (_, _, {onAccepted}) async =>
                  throw StateError('Attached audio used recording route'),
              onSend: (text, files, {onAccepted}) {
                expect(text, 'Keep typed text');
                expect(files.single.type, AttachmentType.audio);
                sends++;
                handoff = onAccepted;
                return sends == 1 ? pending.future : nextAdmission.future;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      final container = ProviderScope.containerOf(tester.element(field));
      PickedAttachment recording(String name) => PickedAttachment(
        path: '${tempDir.path}/$name',
        name: name,
        size: 3,
        mimeType: 'audio/wav',
        type: AttachmentType.audio,
      );
      container
          .read(pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier)
          .state = [
        recording('submitted.wav'),
      ];
      await tester.enterText(field, 'Keep typed text');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(sends, 1, reason: 'Caption and file must use attachment route');
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(
        tester
            .widget<AttachmentPreview>(find.byType(AttachmentPreview))
            .attachments
            .map((item) => item.name),
        contains('submitted.wav'),
      );
      handoff!(17);
      handoff!(17); // Defensive duplicate callback does not mutate new drafts.
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AttachmentPreview>(find.byType(AttachmentPreview))
            .attachments,
        isEmpty,
      );
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      await tester.enterText(field, 'Keep typed text');
      container
          .read(pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier)
          .state = [
        recording('next.wav'),
      ];
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey(ScenarioKeys.chatSendButton));
      expect(button, findsOneWidget);
      tester.widget<TextField>(field).onSubmitted?.call('Keep typed text');
      await tester.pump();
      expect(sends, 2);
      pending.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      nextAdmission.complete(false);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AttachmentPreview>(find.byType(AttachmentPreview))
            .attachments
            .map((item) => item.name),
        contains('next.wav'),
      );
      expect(
        tester.widget<TextField>(field).controller!.text,
        'Keep typed text',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    for (final throws in [false, true]) {
      _testWidgets(
        'picked audio denied or failed admission retains attachment: $throws',
        (tester) async {
          await tester.pumpWidget(
            createTestApp(
              overrides: overrides,
              child: Scaffold(
                body: ChatInput(
                  attachmentOwner: _testAttachmentOwner,
                  onSendAudio: (_, _, {onAccepted}) async =>
                      throw StateError('Picked audio used recording path'),
                  onSend: (_, _, {onAccepted}) async {
                    if (throws) throw StateError('Synthetic preflight failure');
                    return false;
                  },
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final field = find.byKey(const ValueKey(ScenarioKeys.chatInput));
          final container = ProviderScope.containerOf(tester.element(field));
          container
              .read(
                pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier,
              )
              .state = [
            PickedAttachment(
              path: '${tempDir.path}/retained.wav',
              name: 'retained.wav',
              size: 3,
              mimeType: 'audio/wav',
              type: AttachmentType.audio,
            ),
          ];
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
          );
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<AttachmentPreview>(find.byType(AttachmentPreview))
                .attachments
                .map((item) => item.name),
            contains('retained.wav'),
          );
          // Retained voice owns the existing single-recording composer slot.
          // The user removes it before the microphone can start another one.
          expect(find.byKey(const ValueKey('chat-composer-mic')), findsNothing);
          expect(
            find.byKey(const ValueKey('chat-composer-send')),
            findsOneWidget,
          );
        },
      );
    }

    _testWidgets('composer insert uses caret without clobbering draft', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) => true,
            ),
          ),
        ),
      );
      await tester.pump();
      final inputFinder = find.byKey(const ValueKey(ScenarioKeys.chatInput));
      await tester.enterText(inputFinder, 'alpha omega');
      final input = tester.widget<TextField>(inputFinder);
      input.controller!.selection = const TextSelection.collapsed(offset: 5);
      final container = ProviderScope.containerOf(tester.element(inputFinder));

      container.read(composerInsertProvider.notifier).state = '> quoted';
      await tester.pump();

      expect(input.controller!.text, 'alpha\n> quoted\n omega');
      expect(input.controller!.selection.baseOffset, 'alpha\n> quoted'.length);
      expect(container.read(composerInsertProvider), isEmpty);
    });

    for (final (pendingStart, cancelThrows) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      _testWidgets(
        'removal retains recorder owner ($pendingStart, $cancelThrows)',
        (tester) async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final recorder = _RemovalAudioRecorderService(
            pendingStart,
            cancelThrows,
          );
          audioRecorder.dispose();
          audioRecorder = recorder;
          final result = createTestOverrides(
            models: [testModelClaude35, testModelOpenAI, testModelReasoning],
            audioRecorderService: recorder,
          );
          await db.close();
          db = result.db;
          overrides = <Override>[
            ...result.overrides,
            ...streamOverrides(),
            selectedModelKeyProvider.overrideWithBuild(
              (_, notifier) => testModelOpenAI.uniqueKey,
            ),
          ];
          await tester.pumpWidget(
            createTestApp(
              overrides: overrides,
              child: Scaffold(
                body: ChatInput(
                  attachmentOwner: _testAttachmentOwner,
                  onSend: (_, _, {onAccepted}) => true,
                  onSendAudio: (_, _, {onAccepted}) async => true,
                ),
              ),
            ),
          );
          await tester.pump();
          final mic = tester.widget<PillIconButton>(
            find.ancestor(
              of: find.byIcon(AppIcons.micNone),
              matching: find.byType(PillIconButton),
            ),
          );
          mic.onLongPressStart!(const LongPressStartDetails());
          await tester.pump();
          expect(recorder.starts, 1);
          await tester.pumpWidget(const SizedBox.shrink());
          // A native callback may still arrive while cancellation is pending.
          recorder.amplitude?.call(0.5);
          recorder.pending?.complete(true);
          await tester.pump();
          await tester.pump();
          expect(recorder.cancels, 1);
          expect(tester.takeException(), isNull);
          if (cancelThrows) {
            final failure = logs.singleWhere(
              (line) => line.contains('event=chat.recording_cancel.failed'),
            );
            expect(failure, contains('errorCode=operation_invalid_state'));
            expect(failure, contains('errorType=StateError'));
          } else {
            expect(
              logs.any(
                (line) => line.contains('phase=dispose_cancel_returned'),
              ),
              isTrue,
            );
          }
        },
      );
    }

    _testWidgets(
      'start failure resets recorder phase for the next long press',
      (tester) async {
        audioRecorder.dispose();
        final throwingRecorder = _ThrowingStartAudioRecorderService();
        audioRecorder = throwingRecorder;
        final result = createTestOverrides(
          models: [testModelClaude35, testModelOpenAI, testModelReasoning],
          audioRecorderService: audioRecorder,
        );
        await db.close();
        db = result.db;
        overrides = <Override>[
          ...result.overrides,
          ...streamOverrides(),
          selectedModelKeyProvider.overrideWithBuild(
            (_, notifier) => testModelOpenAI.uniqueKey,
          ),
        ];

        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
                onSendAudio: (_, _, {onAccepted}) async => true,
              ),
            ),
          ),
        );
        await tester.pump();

        final microphone = find.byIcon(AppIcons.micNone);
        await tester.longPress(microphone);
        await tester.pump();

        expect(throwingRecorder.startAttempts, 1);
        expect(
          find.text('Recording was interrupted. Please try again.'),
          findsOneWidget,
        );

        await tester.longPress(microphone);
        await tester.pump();

        expect(throwingRecorder.startAttempts, 2);
        expect(
          find.text('Recording was interrupted. Please try again.'),
          findsOneWidget,
        );

        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      },
    );

    for (final take in ['silent', 'short']) {
      _testWidgets('$take mic take sends nothing and explains why', (
        tester,
      ) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        audioRecorder.dispose();
        final native = _FakeAudioRecorderClient()
          ..output = voiceWav(
            milliseconds: take == 'short' ? 100 : 5000,
            amplitude: take == 'silent' ? 0 : 6000,
          );
        audioRecorder = AudioRecorderService(
          recorder: native,
          temporaryDirectoryProvider: () async => tempDir,
        );
        final result = createTestOverrides(
          models: [testModelOpenAI],
          audioRecorderService: audioRecorder,
        );
        await db.close();
        db = result.db;
        var sends = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...result.overrides,
              ...streamOverrides(),
              selectedModelKeyProvider.overrideWithBuild(
                (_, notifier) => testModelOpenAI.uniqueKey,
              ),
            ],
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
                onSendAudio: (_, _, {onAccepted}) async {
                  sends++;
                  return true;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final mic = find.byIcon(AppIcons.micNone);
        final start = tester.widget<PillIconButton>(
          find.ancestor(of: mic, matching: find.byType(PillIconButton)),
        );
        await tester.runAsync(() async {
          start.onLongPressStart!(const LongPressStartDetails());
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!audioRecorder.isRecording &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        expect(audioRecorder.isRecording, isTrue);
        await tester.runAsync(() async {
          start.onLongPressEnd!();
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while ((audioRecorder.isRecording ||
                  audioRecorder.currentRecordingPath != null) &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        expect(sends, 0);
        expect(find.text('No speech detected.'), findsOneWidget);
        final terminal = logs.singleWhere(
          (line) => line.contains('event=chat.recording_stop.degraded'),
        );
        expect(terminal, contains('reason=no_speech'));
        expect(terminal, contains('errorCode=recording_no_speech'));
        expect(
          logs.join(),
          isNot(contains('event=chat.recording_stop.failed')),
        );
        expect(
          tester
              .widget<AttachmentPreview>(find.byType(AttachmentPreview))
              .attachments,
          isEmpty,
        );
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      });
    }

    _testWidgets('null audio path after stop shows interruption feedback', (
      tester,
    ) async {
      audioRecorder.dispose();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final nullStopRecorder = _NullStopAudioRecorderService();
      audioRecorder = nullStopRecorder;
      final result = createTestOverrides(
        models: [testModelClaude35, testModelOpenAI, testModelReasoning],
        audioRecorderService: audioRecorder,
      );
      await db.close();
      db = result.db;
      overrides = <Override>[
        ...result.overrides,
        ...streamOverrides(),
        selectedModelKeyProvider.overrideWithBuild(
          (_, notifier) => testModelOpenAI.uniqueKey,
        ),
      ];

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ChatInput(
              attachmentOwner: _testAttachmentOwner,
              onSend: (_, _, {onAccepted}) => true,
              onSendAudio: (_, _, {onAccepted}) async => true,
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.longPress(find.byIcon(AppIcons.micNone));
      await tester.pump();

      expect(nullStopRecorder.stopAttempts, 1);
      final failure = logs.singleWhere(
        (line) => line.contains('event=chat.recording_stop.failed'),
      );
      expect(failure, contains('reason=audio_result_missing'));
      expect(failure, contains('errorCode=recording_audio_missing'));
      expect(
        find.text('Recording was interrupted. Please try again.'),
        findsOneWidget,
      );

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    group('single action slot', () {
      Finder mic() => find.byIcon(AppIcons.micNone);
      Finder sendButton() =>
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton));
      Finder field() => find.byKey(const ValueKey(ScenarioKeys.chatInput));

      Future<void> show(
        WidgetTester tester, {
        bool isLoading = false,
        VoidCallback? onStop,
        void Function(String, List<Object>)? onSendAudio,
        bool withAudio = true,
      }) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
                onSendAudio: withAudio
                    ? (_, _, {onAccepted}) async => true
                    : null,
                isLoading: isLoading,
                onStop: onStop,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
      }

      _testWidgets('mobile mic tap hints and hold records without a caption', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        overrides.add(selectedModelProvider.overrideWithValue(testModelOpenAI));
        Future<void> waitForRecording(bool recording) async {
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (audioRecorder.isRecording != recording &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }

        await show(tester);
        await tester.tap(mic());
        await tester.pump();
        expect(find.text('Hold to record voice message'), findsOneWidget);
        // A separate hold must not inherit the previous tap's visible hint.
        ScaffoldMessenger.of(tester.element(mic())).removeCurrentSnackBar();
        await tester.pumpAndSettle();
        final hold = await tester.startGesture(tester.getCenter(mic()));
        await tester.pump(const Duration(milliseconds: 600));
        await tester.runAsync(() => waitForRecording(true));
        await tester.pump();
        expect(audioRecorder.isRecording, isTrue);
        expect(find.text('Hold to record voice message'), findsNothing);
        expect(find.byTooltip('Hold to record voice message'), findsNothing);
        await tester.runAsync(() async {
          await hold.moveBy(const Offset(-150, 0));
          await hold.up();
          await waitForRecording(false);
        });
        await tester.pump();
        expect(audioRecorder.isRecording, isFalse);
      });

      _testWidgets('an empty composer offers the mic and nothing else', (
        tester,
      ) async {
        await show(tester);

        expect(mic(), findsOneWidget);
        expect(sendButton(), findsNothing);
        expect(find.byType(PillSendButton), findsNothing);
      });

      _testWidgets('one typed character morphs the slot into send', (
        tester,
      ) async {
        await show(tester);
        final slotBefore = tester.getRect(
          find.byKey(const ValueKey('chat-composer-action-switcher')),
        );

        await tester.enterText(field(), 'h');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 110));
        final entering = tester.widget<FadeTransition>(
          find
              .ancestor(of: sendButton(), matching: find.byType(FadeTransition))
              .first,
        );
        expect(entering.opacity.value, lessThan(1));
        await tester.pump(const Duration(milliseconds: 240));

        expect(sendButton(), findsOneWidget);
        expect(mic(), findsNothing);
        expect(
          tester.getRect(
            find.byKey(const ValueKey('chat-composer-action-switcher')),
          ),
          slotBefore,
        );

        // Deleting the only character brings the mic straight back.
        await tester.enterText(field(), '');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(mic(), findsOneWidget);
        expect(sendButton(), findsNothing);
      });

      _testWidgets('without an audio handler the slot is a disabled send', (
        tester,
      ) async {
        await show(tester, withAudio: false);

        expect(mic(), findsNothing);
        expect(sendButton(), findsOneWidget);
        expect(
          tester.widget<PillSendButton>(find.byType(PillSendButton)).canSend,
          isFalse,
        );
      });

      _testWidgets('a running generation holds the slot on stop', (
        tester,
      ) async {
        var stops = 0;
        await show(tester, isLoading: true, onStop: () => stops++);

        expect(mic(), findsNothing);
        expect(sendButton(), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(PillSendButton),
            matching: find.byKey(const ValueKey(true)),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(AppIcons.arrowUpward), findsNothing);

        await tester.tap(sendButton());
        await tester.pump();
        expect(stops, 1);
      });

      for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
        _testWidgets(
          'disabled streaming composer Stop handles ${key.debugName}',
          (tester) async {
            var sends = 0;
            var stops = 0;
            await tester.pumpWidget(
              createTestApp(
                overrides: [
                  ...overrides,
                  draftProvider.overrideWith(_RestoredDraftNotifier.new),
                ],
                child: Scaffold(
                  body: ChatInput(
                    attachmentOwner: _testAttachmentOwner,
                    enabled: false,
                    isLoading: true,
                    onSend: (_, _, {onAccepted}) {
                      sends++;
                      return true;
                    },
                    onStop: () => stops++,
                  ),
                ),
              ),
            );
            await tester.pump();
            final editor = tester.widget<EditableText>(
              find.byType(EditableText),
            );
            expect(
              tester.widget<TextField>(find.byType(TextField)).enabled,
              isFalse,
            );
            expect(editor.controller.text, 'unbound');
            final action = find.byKey(const ValueKey('chat-composer-send'));
            bool stopHasFocus() => Focus.of(tester.element(action)).hasFocus;
            for (var i = 0; i < 20 && !stopHasFocus(); i++) {
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
            }
            expect(stopHasFocus(), isTrue);
            expect(editor.focusNode.hasFocus, isFalse);
            await tester.sendKeyEvent(key);
            await tester.pump();
            expect(stops, 1);
            expect(sends, 0);
            expect(editor.controller.text, 'unbound');
          },
        );
      }

      _testWidgets('streaming Stop without a callback remains unfocusable', (
        tester,
      ) async {
        await show(tester, isLoading: true, withAudio: false);
        final focus = tester.widget<Focus>(
          find.byKey(const ValueKey('chat-composer-action-focus')),
        );
        expect(focus.canRequestFocus, isFalse);
      });

      _testWidgets(
        'stop ring runs only while generating and motion is allowed',
        (tester) async {
          Future<void> showButton({
            required bool loading,
            bool reduced = false,
          }) {
            return tester.pumpWidget(
              createTestApp(
                overrides: overrides,
                child: MediaQuery(
                  data: MediaQueryData(disableAnimations: reduced),
                  child: Scaffold(
                    body: PillSendButton(
                      isLoading: loading,
                      canSend: true,
                      onSend: () {},
                      onStop: () {},
                    ),
                  ),
                ),
              ),
            );
          }

          await showButton(loading: false);
          await tester.pump(const Duration(seconds: 1));
          expect(tester.binding.transientCallbackCount, 0);

          await showButton(loading: true);
          await tester.pump(const Duration(seconds: 1));
          expect(tester.binding.transientCallbackCount, greaterThan(0));

          await showButton(loading: true, reduced: true);
          await tester.pump(const Duration(seconds: 1));
          expect(tester.binding.transientCallbackCount, 0);

          await showButton(loading: false);
          await tester.pump(const Duration(seconds: 1));
          expect(tester.binding.transientCallbackCount, 0);
        },
      );

      _testWidgets('focus heats the open corner', (tester) async {
        await show(tester);
        final input = field();
        expect(
          tester
              .widget<ComposerCardFrame>(find.byType(ComposerCardFrame))
              .focused,
          isFalse,
        );
        await tester.tap(input);
        await tester.pump();
        expect(
          tester
              .widget<ComposerCardFrame>(find.byType(ComposerCardFrame))
              .focused,
          isTrue,
        );
        expect(
          tester.widget<OpenCornerBox>(find.byType(OpenCornerBox)).hot,
          isTrue,
        );
      });

      _testWidgets('drop target makes the composer frame hot', (tester) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: ChatInput(
                attachmentOwner: _testAttachmentOwner,
                onSend: (_, _, {onAccepted}) => true,
                dropTarget: true,
              ),
            ),
          ),
        );
        expect(
          tester
              .widget<ComposerCardFrame>(find.byType(ComposerCardFrame))
              .dropTarget,
          isTrue,
        );
        expect(
          tester.widget<OpenCornerBox>(find.byType(OpenCornerBox)).hot,
          isTrue,
        );
      });

      _testWidgets('touch tool slot responds at its outer edge', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        var taps = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Scaffold(
              body: Center(
                child: PillIconButton(
                  icon: AppIcons.travelExplore,
                  onTap: () => taps++,
                  tooltip: 'Web Search',
                  isToggle: true,
                ),
              ),
            ),
          ),
        );
        final slot = tester.getRect(find.byType(PillIconButton));
        expect(slot.width, 44);
        await tester.tapAt(Offset(slot.left + 1, slot.center.dy));
        expect(taps, 1);
      });
    });
  });
}

class _FakeAudioRecorderClient implements AudioRecorderClient {
  final _stateController = StreamController<RecordState>.broadcast();
  final _amplitudeController = StreamController<Amplitude>.broadcast();

  List<int> output = voiceWav();
  String? _activePath;

  @override
  Future<void> cancel() async {
    final path = _activePath;
    _activePath = null;
    if (path != null) {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    }
    _stateController.add(RecordState.stop);
  }

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _amplitudeController.close();
  }

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> isRecording() async => _activePath != null;

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      _amplitudeController.stream;

  @override
  Stream<RecordState> onStateChanged() => _stateController.stream;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    _activePath = path;
    File(path).writeAsBytesSync([1]);
    _stateController.add(RecordState.record);
  }

  @override
  Future<String?> stop() async {
    final path = _activePath;
    _activePath = null;
    if (path != null) {
      File(path).writeAsBytesSync(output);
    }
    _stateController.add(RecordState.stop);
    return path;
  }
}

class _ThrowingStartAudioRecorderService extends AudioRecorderService {
  _ThrowingStartAudioRecorderService()
    : super(recorder: _FakeAudioRecorderClient());

  int startAttempts = 0;

  @override
  Future<bool> startRecording({
    void Function(double amplitude)? onAmplitude,
    VoidCallback? onMaxDuration,
  }) async {
    startAttempts++;
    throw StateError('injected start failure');
  }
}

class _NullStopAudioRecorderService extends AudioRecorderService {
  _NullStopAudioRecorderService() : super(recorder: _FakeAudioRecorderClient());

  int stopAttempts = 0;

  @override
  Future<bool> startRecording({
    void Function(double amplitude)? onAmplitude,
    VoidCallback? onMaxDuration,
  }) async {
    return true;
  }

  @override
  Future<String?> stopRecording() async {
    stopAttempts++;
    return null;
  }
}

class _DraftFilePicker extends FilePickerService {
  _DraftFilePicker(this.attachment);
  PickedAttachment attachment;
  @override
  Future<List<PickedAttachment>> pickDocuments({
    bool allowMultiple = true,
    List<String>? allowedExtensions,
    List<AttachmentRejection>? rejections,
  }) async => [attachment];
}

class _FailingDraftNotifier extends DraftNotifier {
  @override
  Future<void> clearDraft(String? conversationId) async {
    throw StateError('synthetic draft cleanup failure');
  }
}

class _RemovalAudioRecorderService extends AudioRecorderService {
  _RemovalAudioRecorderService(bool pendingStart, this.cancelThrows)
    : pending = pendingStart ? Completer<bool>() : null,
      super(recorder: _FakeAudioRecorderClient());

  final bool cancelThrows;
  final Completer<bool>? pending;
  void Function(double)? amplitude;
  int starts = 0;
  int cancels = 0;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> startRecording({
    void Function(double)? onAmplitude,
    VoidCallback? onMaxDuration,
  }) async {
    starts++;
    amplitude = onAmplitude;
    return pending?.future ?? true;
  }

  @override
  Future<void> cancelRecording() async {
    cancels++;
    if (cancelThrows) throw StateError('Synthetic cancel failure');
  }
}

class _AcquisitionFilePicker extends _DraftFilePicker {
  _AcquisitionFilePicker(super.attachment);
  Object? failure;
  bool cancel = false;
  List<PickedAttachment>? gallery;
  List<AttachmentRejection> refusals = const [];

  Future<List<PickedAttachment>> _acquire([
    List<AttachmentRejection>? rejections,
  ]) async {
    if (failure case final error?) throw error;
    rejections?.addAll(refusals);
    return cancel ? [] : [attachment];
  }

  @override
  Future<List<PickedAttachment>> pickDocuments({
    bool allowMultiple = true,
    List<String>? allowedExtensions,
    List<AttachmentRejection>? rejections,
  }) => _acquire(rejections);

  @override
  Future<List<PickedAttachment>> pickMultipleImages({
    List<AttachmentRejection>? rejections,
  }) => gallery == null ? _acquire(rejections) : Future.value(gallery);

  @override
  Future<PickedAttachment?> pickImage(ImageSource source) async =>
      (await _acquire()).firstOrNull;
}
