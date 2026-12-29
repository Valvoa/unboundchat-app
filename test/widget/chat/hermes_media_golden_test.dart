// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_bubble.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

class _Vault implements HermesMediaVaultPort {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in rendering fixture');
}

/// Serves one tiny PNG so the inline image path can be driven end to end.
class _ImageVault implements HermesMediaVaultPort {
  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async => _ImageLease(version);

  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      Uint8List.fromList(_onePixelPng);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in rendering fixture');
}

class _ImageLease implements HermesMediaReadLease {
  _ImageLease(this.version);

  @override
  final HermesMediaAssetVersion version;

  @override
  int get size => _onePixelPng.length;

  @override
  String get sha256 => 'fixture';

  @override
  Stream<List<int>> get plaintext => Stream.value(_onePixelPng);

  @override
  void requestCancel() {}

  @override
  Future<void> get settled => Future<void>.value();

  @override
  Future<void> close() async {}
}

/// A 1x1 opaque PNG, small enough to keep the fixture literal.
final List<int> _onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
  'IQAAAABJRU5ErkJggg==',
);

const HermesStoredMedia _imageAsset = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
  direction: HermesMessageDirection.inbound,
  kind: HermesMediaKind.image,
  mimeType: 'image/png',
  displayName: 'Synthetic preview.png',
  state: HermesMediaAssetState.ready,
  size: 123456,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

class _Picker implements HermesMediaPickerPort {
  HermesMediaExportScope? sharedScope;
  bool revoked = false;
  @override
  Future<HermesMediaExportResult> export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  }) async {
    sharedScope = scope;
    scope?.add(() => revoked = true);
    return HermesMediaExportResult.shared;
  }

  @override
  bool get canExport => true;
  @override
  bool get canSave => true;
  @override
  bool get canShare => true;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No picker action in rendering fixture');
}

HermesStoredMedia _asset(int index) => HermesStoredMedia(
  version: const HermesMediaAssetVersion(
    '11111111-1111-4111-8111-111111111111',
    1,
  ),
  direction: HermesMessageDirection.inbound,
  kind: index % 3 == 0 ? HermesMediaKind.voice : HermesMediaKind.document,
  mimeType: index % 3 == 0 ? 'audio/ogg' : 'application/pdf',
  displayName: index % 3 == 0
      ? 'Synthetic voice reply.ogg'
      : 'Synthetic notes for a very long document name — September.pdf',
  state: index % 5 == 1
      ? HermesMediaAssetState.unavailable
      : HermesMediaAssetState.ready,
  size: 123456,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });
  testWidgets('a card share keeps route ownership after a bubble unmounts', (
    tester,
  ) async {
    final picker = _Picker();
    final scope = HermesMediaExportScope();
    var visible = true;
    late StateSetter redraw;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesMediaVaultProvider.overrideWithValue(_Vault()),
          hermesMediaPickerProvider.overrideWithValue(picker),
          hermesMessageMediaProvider.overrideWith(
            (ref, id) => Stream.value(_asset(2)),
          ),
        ],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              redraw = setState;
              return visible
                  ? HermesMediaBubble(localMessageId: 2, exportScope: scope)
                  : const SizedBox();
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // A document is one card now, and the card is the only control: the
    // actions live in its long-press menu, not in a loose row of buttons.
    final card = find.byKey(const ValueKey('hermes-media-file-2'));
    expect(find.widgetWithText(TextButton, 'Share'), findsNothing);
    expect(tester.getSize(card).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(card).width, greaterThanOrEqualTo(44));
    await tester.longPress(card);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(picker.sharedScope, same(scope));
    redraw(() => visible = false);
    await tester.pumpAndSettle();
    expect(scope.isClosed, isFalse);
    expect(picker.revoked, isFalse);
    scope.close();
    expect(picker.revoked, isTrue);
  });
  testWidgets('the inline image preview decodes bounded to its layout box', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesMediaVaultProvider.overrideWithValue(_ImageVault()),
          hermesMediaPickerProvider.overrideWithValue(_Picker()),
          hermesMessageMediaProvider.overrideWith(
            (ref, id) => Stream.value(_imageAsset),
          ),
        ],
        child: const Scaffold(body: HermesMediaBubble(localMessageId: 3)),
      ),
    );
    await tester.pumpAndSettle();
    // No tap: a small received picture appears by itself.
    expect(find.widgetWithText(TextButton, 'Tap to view'), findsNothing);

    final image = tester.widget<Image>(find.byType(Image));
    expect(image.image, isA<ResizeImage>());
    final resized = image.image as ResizeImage;
    expect(
      resized.height,
      (hermesMediaBubbleImageHeight * tester.view.devicePixelRatio).round(),
    );
    expect(
      resized.width,
      (hermesMediaBubbleImageWidth * tester.view.devicePixelRatio).round(),
    );
    expect(resized.allowUpscaling, isFalse);
  });

  final cases = [
    (
      name: 'light_portrait',
      size: const Size(412, 892),
      brightness: Brightness.light,
      scale: 1.0,
      locale: const Locale('en'),
      color: Colors.blue,
    ),
    (
      name: 'dark_large',
      size: const Size(412, 892),
      brightness: Brightness.dark,
      scale: 2.0,
      locale: const Locale('en'),
      color: Colors.orange,
    ),
    (
      name: 'rtl_large',
      size: const Size(412, 892),
      brightness: Brightness.light,
      scale: 2.0,
      locale: const Locale('en'),
      color: Colors.purple,
    ),
    (
      name: 'landscape',
      size: const Size(892, 412),
      brightness: Brightness.dark,
      scale: 1.0,
      locale: const Locale('en'),
      color: Colors.blue,
    ),
  ];
  for (final item in cases) {
    testWidgets('media rendered review ${item.name}', (tester) async {
      if (item.name == 'landscape') {
        AppLayoutClass.debugOverride = AppLayoutClass.phone;
        addTearDown(() => AppLayoutClass.debugOverride = null);
      }
      tester.view.physicalSize = item.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final vault = _Vault();
      final picker = _Picker();
      await tester.pumpWidget(
        createTestApp(
          locale: item.locale,
          theme: AppTheme.fromSeed(item.color, item.brightness),
          overrides: [
            hermesMediaVaultProvider.overrideWithValue(vault),
            hermesMediaPickerProvider.overrideWithValue(picker),
            hermesMessageMediaProvider.overrideWith(
              (ref, id) => Stream.value(_asset(id)),
            ),
          ],
          child: Directionality(
            textDirection: item.name == 'rtl_large'
                ? TextDirection.rtl
                : TextDirection.ltr,
            child: MediaQuery(
              data: MediaQueryData(
                size: item.size,
                textScaler: TextScaler.linear(item.scale),
                disableAnimations: true,
              ),
              child: RepaintBoundary(
                key: const ValueKey('media-review'),
                child: AppCanvas(
                  child: Scaffold(
                    body: SafeArea(
                      child: Column(
                        children: [
                          Expanded(
                            child: ListView.builder(
                              itemCount: 30,
                              itemBuilder: (_, id) => Padding(
                                padding: const EdgeInsets.all(12),
                                child: HermesMediaBubble(localMessageId: id),
                              ),
                            ),
                          ),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight: item.size.height * .48,
                            ),
                            child: HermesChatInput(
                              onSend: (_) async {},
                              mediaPicker: picker,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(const ValueKey('media-review')),
        matchesGoldenFile('goldens/hermes_media_${item.name}.png'),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }
}
