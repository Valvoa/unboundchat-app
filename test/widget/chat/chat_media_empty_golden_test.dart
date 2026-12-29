// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _RepresentativeImageLoader implements ChatImageLoader {
  const _RepresentativeImageLoader(this.bytes);

  final Uint8List bytes;

  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async => ChatImageData(bytes: bytes, mimeType: 'image/png');
}

Future<Uint8List> _representativeImage() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const size = Size(280, 320);
  canvas.drawRect(
    Offset.zero & size,
    Paint()
      ..shader = ui.Gradient.linear(
        Offset.zero,
        const Offset(280, 320),
        const [Color(0xff172c59), Color(0xff4264ad), Color(0xffa7d9d5)],
        const [0, .5, 1],
      ),
  );
  canvas.drawCircle(
    const Offset(180, 110),
    64,
    Paint()..color = const Color(0xffd2e7db),
  );
  canvas.drawPath(
    Path()
      ..moveTo(0, 280)
      ..lineTo(100, 155)
      ..lineTo(178, 280)
      ..lineTo(280, 175)
      ..lineTo(280, 320)
      ..close(),
    Paint()..color = const Color(0xff102746),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(280, 320);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  late Uint8List representativeBytes;
  setUpAll(() async {
    await loadDesignGoldenFonts();
    representativeBytes = await _representativeImage();
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} generated image golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final imageUrl =
              'data:image/png;base64,${base64Encode(representativeBytes)}';
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              chatImageLoaderProvider.overrideWithValue(
                _RepresentativeImageLoader(representativeBytes),
              ),
            ],
            home: AppCanvas(
              child: Scaffold(
                body: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: GeneratedImageBubble(
                      message: buildTestMessage(
                        id: 945,
                        role: MessageRole.assistant,
                        content: imageUrl,
                      ),
                      imageUrl: imageUrl,
                      freshArrival: true,
                    ),
                  ),
                ),
              ),
            ),
          );
          final image = tester.widget<Image>(find.byType(Image));
          await tester.runAsync(
            () =>
                precacheImage(image.image, tester.element(find.byType(Image))),
          );
          await tester.pump();
          await expectLater(
            find.byType(Scaffold),
            matchesGoldenFile(
              'goldens/generated_image_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );

      testWidgets('${brightness.name} ${formFactor.name} no model golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: const AppCanvas(
            child: Scaffold(body: ChatEmptyState(hasModel: false)),
          ),
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/no_model_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
