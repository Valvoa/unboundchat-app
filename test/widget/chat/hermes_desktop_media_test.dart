// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_bubble.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';

import '../../helpers/test_app.dart';
import 'chat_image_preview_test.dart' show previewPng;

class _Vault extends Fake implements HermesMediaVaultPort {
  _Vault(this.bytes);
  final Uint8List bytes;
  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      bytes;
}

class _Interaction implements TrustedPlatformInteractionRunner {
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) =>
      action();
}

HermesStoredMedia _asset(HermesMediaKind kind) => HermesStoredMedia(
  version: const HermesMediaAssetVersion(
    '11111111-1111-4111-8111-111111111111',
    1,
  ),
  direction: HermesMessageDirection.inbound,
  kind: kind,
  mimeType: kind == HermesMediaKind.image
      ? 'image/png'
      : 'application/octet-stream',
  displayName: kind == HermesMediaKind.image ? 'received.png' : 'received.bin',
  state: HermesMediaAssetState.ready,
  size: 2048,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

void main() {
  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    for (final kind in [HermesMediaKind.image, HermesMediaKind.document]) {
      testWidgets('$platform received $kind keeps view/save and honest share', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        try {
          final bytes = (await tester.runAsync(() => previewPng(80, 60)))!;
          final vault = _Vault(bytes);
          final picker = HermesMediaPicker(
            files: FilePickerService(),
            vault: vault,
            platformInteractions: _Interaction(),
          );
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                hermesMediaVaultProvider.overrideWithValue(vault),
                hermesMediaPickerProvider.overrideWithValue(picker),
                hermesMessageMediaProvider.overrideWith(
                  (ref, id) => Stream.value(_asset(kind)),
                ),
                hermesMarkMediaPlayedProvider.overrideWithValue(
                  (version) async {},
                ),
              ],
              child: const Scaffold(body: HermesMediaBubble(localMessageId: 7)),
            ),
          );
          await tester.pumpAndSettle();
          if (kind == HermesMediaKind.image) {
            expect(find.byType(Image), findsOneWidget);
            await tester.tap(
              find.byKey(const ValueKey('hermes-media-image-7')),
            );
            await tester.pumpAndSettle();
            final viewer = tester.widget<FullScreenImageView>(
              find.byType(FullScreenImageView),
            );
            expect(viewer.canSave, isTrue);
            // Only iOS and Android wait for a share to finish reading the
            // vault's temporary file, so desktop offers Save instead.
            expect(viewer.canShare, isFalse);
          } else {
            // Unknown files use the existing menu after a read-only hand-off
            // reports no handler. That hand-off remains Android-only.
            await tester.tap(find.byKey(const ValueKey('hermes-media-file-7')));
            await tester.pumpAndSettle();
            final save = tester.widget<InkWell>(
              find
                  .ancestor(
                    of: find.text('Save to device'),
                    matching: find.byType(InkWell),
                  )
                  .first,
            );
            final share = tester.widget<InkWell>(
              find
                  .ancestor(
                    of: find.text('Share'),
                    matching: find.byType(InkWell),
                  )
                  .first,
            );
            expect(save.onTap, isNotNull);
            expect(share.onTap, isNull);
          }
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }
}
