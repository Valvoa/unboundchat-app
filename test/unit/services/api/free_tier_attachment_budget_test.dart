// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/openrouter/free_tier_context_budget.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/file/image_compression_service.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../byoc/provider_fixtures.dart';

void main() {
  final logs = <String>[];
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = false;
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = null;
    AppConfig.debugApplePureByokOverride = null;
    AppLogger.instance.clearSessionSink();
  });

  OpenRouterService client(FixtureAdapter adapter, {bool free = true}) {
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    return free
        ? OpenRouterService.freeTier(deviceId: 'synthetic-device', dio: dio)
        : OpenRouterService(apiKey: 'synthetic-key', dio: dio);
  }

  ResponseBody answer() => ResponseBody.fromString('data: [DONE]\n\n', 200);
  ImageAttachment image(int wireLength) => ImageAttachment(
    base64Data: 'a' * (wireLength - 'data:image/png;base64,'.length),
    mimeType: 'image/png',
  );
  ChatMessage message(int wireLength) => ChatMessage(
    role: 'user',
    content: 'PRIVATE_SENTINEL',
    images: [image(wireLength)],
  );

  late ImageAttachment photo;
  setUpAll(() {
    final pixels = img.Image(width: 2000, height: 1500);
    final random = Random(42);
    final data = pixels.data!.toUint8List();
    for (var i = 0; i < data.length; i++) {
      data[i] = random.nextInt(256);
    }
    final jpeg = img.encodeJpg(
      pixels,
      quality: 85,
      chroma: img.JpegChroma.yuv420,
    );
    expect(jpeg.length, lessThanOrEqualTo(3 * 1024 * 1024));
    final bytes = Uint8List(3 * 1024 * 1024);
    bytes.setAll(0, jpeg);
    photo = ImageAttachment(
      base64Data: base64Encode(bytes),
      mimeType: 'image/jpeg',
    );
  });

  for (final count in [1, 3]) {
    test('$count 3 MiB photos are downscaled and sent once', () async {
      final adapter = FixtureAdapter((_) => answer());
      final originals = List.filled(count, photo);
      await client(adapter)
          .streamMessage(
            modelId: 'test',
            messages: [
              ChatMessage(role: 'user', content: 'photo', images: originals),
            ],
          )
          .drain<void>();
      expect(adapter.requests, hasLength(1));
      final rows = adapter.requests.single.data['messages'] as List;
      final urls = [
        for (final row in rows)
          if (row['content'] is List)
            for (final part in row['content'])
              if (part['type'] == 'image_url')
                part['image_url']['url'] as String,
      ];
      expect(urls, hasLength(count));
      expect(
        urls.every((url) => url.length <= freeTierMaxAttachmentDataChars),
        isTrue,
      );
      expect(
        urls.fold(0, (sum, url) => sum + url.length),
        lessThanOrEqualTo(freeTierMaxAggregateAttachmentChars),
      );
      for (final url in urls) {
        final decoded = img.decodeJpg(base64Decode(url.split(',').last))!;
        expect(max(decoded.width, decoded.height), lessThanOrEqualTo(2048));
      }
      expect(originals.every((image) => identical(image, photo)), isTrue);
      expect(photo.base64Data.length, greaterThan(4000000));
      expect(logs.join(), contains('phase=images_resized'));
    });
  }

  test(
    'high-detail image can borrow unused space from a simple image',
    () async {
      final minimum = await ImageCompressionService().compressBytesForBudget(
        base64Decode(photo.base64Data),
        maxBytes: 0,
      );
      final reserved = 1500000 - (base64Encode(minimum).length + 22 + 20000);
      final simpleJpeg = img.encodeJpg(img.Image(width: 100, height: 100));
      final simpleBytes = Uint8List(3 * 1024 * 1024)..setAll(0, simpleJpeg);
      final simple = ImageAttachment(
        base64Data: base64Encode(simpleBytes),
        mimeType: 'image/jpeg',
      );
      final adapter = FixtureAdapter((_) => answer());
      await client(adapter)
          .streamMessage(
            modelId: 'test',
            messages: [
              ChatMessage(
                role: 'user',
                content: 'photos',
                images: [photo, simple],
                audioFiles: [
                  AudioAttachment(
                    base64Data: 'a' * (reserved ~/ 2),
                    format: 'wav',
                  ),
                  AudioAttachment(
                    base64Data: 'a' * (reserved - reserved ~/ 2),
                    format: 'wav',
                  ),
                ],
              ),
            ],
          )
          .drain<void>();
      expect(adapter.requests, hasLength(1));
      final rows = adapter.requests.single.data['messages'] as List;
      final parts = rows.last['content'] as List;
      final total = parts.fold<int>(
        0,
        (sum, part) =>
            sum +
            switch (part['type']) {
              'image_url' => (part['image_url']['url'] as String).length,
              'input_audio' => (part['input_audio']['data'] as String).length,
              _ => 0,
            },
      );
      expect(total, lessThanOrEqualTo(freeTierMaxAggregateAttachmentChars));
    },
  );

  test('BYOK sends the original 3 MiB photo bytes', () async {
    final adapter = FixtureAdapter((_) => answer());
    await client(adapter, free: false)
        .streamMessage(
          modelId: 'test',
          messages: [
            ChatMessage(role: 'user', content: 'photo', images: [photo]),
          ],
        )
        .drain<void>();
    final rows = adapter.requests.single.data['messages'] as List;
    final row = rows.last;
    expect(
      (row['content'] as List).last['image_url']['url'],
      'data:image/jpeg;base64,${photo.base64Data}',
    );
    expect(logs.join(), isNot(contains('phase=images_resized')));
  });

  test('12 MP photo downscale timing and EXIF orientation', () async {
    final pixels = img.Image(width: 4000, height: 3000);
    // A deterministic spatial pattern avoids a content-bearing fixture.
    final data = pixels.data!.toUint8List();
    for (var i = 0; i < data.length; i++) {
      data[i] = (i * 31 + (i ~/ 12000) * 17) % 256;
    }
    pixels.exif.imageIfd.orientation = 6;
    pixels.exif.imageIfd.imageDescription = 'PRIVATE_METADATA_SENTINEL';
    final jpeg = img.encodeJpg(pixels, quality: 90);
    final stopwatch = Stopwatch()..start();
    final output = await ImageCompressionService().compressBytesForBudget(
      jpeg,
      maxBytes: (freeTierMaxAttachmentDataChars - 22) ~/ 4 * 3,
    );
    stopwatch.stop();
    // Measurement is informational: shared-host contention must not create a
    // flaky timing gate. The lane report records the observed duration.
    // ignore: avoid_print
    print('12 MP downscale: ${stopwatch.elapsedMilliseconds} ms');
    expect(output, isNotNull);
    final decoded = img.decodeJpg(output)!;
    expect(decoded.width, lessThan(decoded.height));
    expect(decoded.height, lessThanOrEqualTo(2048));
    expect(decoded.exif.isEmpty, isTrue);
    expect(decoded.iccProfile, isNull);
  });

  test(
    'retained history images share the budget with current images and audio',
    () async {
      final adapter = FixtureAdapter((_) => answer());
      await client(adapter)
          .streamMessage(
            modelId: 'test',
            messages: [
              ChatMessage(role: 'user', content: 'old', images: [photo]),
              const ChatMessage(role: 'assistant', content: 'answer'),
              ChatMessage(
                role: 'user',
                content: 'new',
                images: [photo],
                audioFiles: [
                  AudioAttachment(base64Data: 'a' * 400000, format: 'wav'),
                ],
              ),
            ],
          )
          .drain<void>();
      final rows = adapter.requests.single.data['messages'] as List;
      var total = 0;
      for (final row in rows) {
        if (row['content'] is! List) continue;
        for (final part in row['content']) {
          if (part['type'] == 'image_url') {
            total += (part['image_url']['url'] as String).length;
          }
          if (part['type'] == 'input_audio') {
            total += (part['input_audio']['data'] as String).length;
          }
        }
      }
      expect(total, lessThanOrEqualTo(freeTierMaxAggregateAttachmentChars));
    },
  );

  test(
    'no image budget remains after audio: refused with diagnostics',
    () async {
      final adapter = FixtureAdapter((_) => answer());
      await expectLater(
        client(adapter)
            .streamMessage(
              modelId: 'test',
              messages: [
                ChatMessage(
                  role: 'user',
                  content: 'photo',
                  images: [photo],
                  audioFiles: [
                    AudioAttachment(base64Data: 'a' * 750000, format: 'wav'),
                    AudioAttachment(base64Data: 'a' * 750000, format: 'wav'),
                  ],
                ),
              ],
            )
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.freeTierAttachmentLimit,
          ),
        ),
      );
      expect(adapter.requests, isEmpty);
      expect(
        logs.join(),
        contains('errorCode=provider_free_tier_attachment_limit'),
      );
    },
  );

  test(
    'binary documents are refused locally with the existing message',
    () async {
      final adapter = FixtureAdapter((_) => answer());
      await expectLater(
        client(adapter)
            .streamMessage(
              modelId: 'test',
              messages: [
                const ChatMessage(
                  role: 'user',
                  content: 'document',
                  files: [
                    FileAttachment(
                      base64Data: 'YQ==',
                      mimeType: 'application/pdf',
                      fileName: 'synthetic.pdf',
                    ),
                  ],
                ),
              ],
            )
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.userMessage,
            'message',
            AppLocalizationsEn().chatContextTooLarge,
          ),
        ),
      );
      expect(adapter.requests, isEmpty);
      expect(
        logs.join(),
        contains('errorCode=provider_free_tier_attachment_limit'),
      );
    },
  );

  test(
    'smallest image still over remaining budget is refused locally',
    () async {
      final adapter = FixtureAdapter((_) => answer());
      await expectLater(
        client(adapter)
            .streamMessage(
              modelId: 'test',
              messages: [
                ChatMessage(
                  role: 'user',
                  content: 'photo',
                  images: [photo],
                  audioFiles: [
                    AudioAttachment(base64Data: 'a' * 749950, format: 'wav'),
                    AudioAttachment(base64Data: 'a' * 749950, format: 'wav'),
                  ],
                ),
              ],
            )
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.freeTierAttachmentLimit,
          ),
        ),
      );
      expect(adapter.requests, isEmpty);
      expect(
        logs.join(),
        contains('errorCode=provider_free_tier_attachment_limit'),
      );
    },
  );

  test('app attachment limits equal the read-only proxy constants', () {
    int readConstant(String path, String name) {
      final match = RegExp(
        '$name = ([0-9_]+);',
      ).firstMatch(File(path).readAsStringSync())!;
      return int.parse(match[1]!.replaceAll('_', ''));
    }

    expect(
      freeTierMaxAttachmentDataChars,
      readConstant(
        'supabase/functions/free-tier-proxy/index.ts',
        'MAX_ATTACHMENT_DATA_CHARS',
      ),
    );
    expect(
      freeTierMaxAggregateAttachmentChars,
      readConstant(
        'supabase/functions/free-tier-proxy/request_limits.ts',
        'MAX_AGGREGATE_ATTACHMENT_CHARS',
      ),
    );
  });

  for (final scenario in ['image', 'audio', 'aggregate', 'history']) {
    test('$scenario overflow is refused before HTTP dispatch', () async {
      final adapter = FixtureAdapter((_) => answer());
      final messages = switch (scenario) {
        'image' => [message(1000001)],
        'audio' => [
          ChatMessage(
            role: 'user',
            content: 'PRIVATE_SENTINEL',
            audioFiles: [
              AudioAttachment(base64Data: 'a' * 1000001, format: 'wav'),
            ],
          ),
        ],
        'aggregate' => [
          ChatMessage(
            role: 'user',
            content: 'PRIVATE_SENTINEL',
            images: [image(750000), image(750001)],
          ),
        ],
        _ => [message(750000), message(750001)],
      };
      await expectLater(
        client(
          adapter,
        ).streamMessage(modelId: 'test', messages: messages).drain<void>(),
        throwsA(
          isA<OpenRouterException>()
              .having((e) => e.code, 'code', 'free_tier_attachment_limit')
              .having(
                (e) => e.rejectionReason,
                'reason',
                scenario == 'image' || scenario == 'audio'
                    ? 'attachment_size'
                    : 'attachment_total_size',
              )
              .having(
                (e) => e.userMessage,
                'visible explanation',
                AppLocalizationsEn().chatContextTooLarge,
              ),
        ),
      );
      expect(adapter.requests, isEmpty);
      if (scenario == 'image') {
        expect(logs.join(), contains('phase=resize_failed'));
        expect(logs.join(), contains('errorType='));
      }
      expect(logs.join(), contains('event=api.provider.failed'));
      expect(
        logs.join(),
        contains('errorCode=provider_free_tier_attachment_limit'),
      );
      expect(logs.join(), contains('retryable=false'));
      expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
    });
  }

  test('exact per-part and aggregate boundaries are admitted', () async {
    final adapter = FixtureAdapter((_) => answer());
    await client(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            message(1000000),
            ChatMessage(
              role: 'user',
              content: 'latest',
              audioFiles: [
                AudioAttachment(base64Data: 'a' * 500000, format: 'wav'),
              ],
            ),
          ],
        )
        .drain<void>();
    expect(adapter.requests, hasLength(1));
  });

  test('BYOK retains its larger attachment allowance', () async {
    final adapter = FixtureAdapter((_) => answer());
    await client(adapter, free: false)
        .streamMessage(modelId: 'test', messages: [message(1500001)])
        .drain<void>();
    expect(adapter.requests, hasLength(1));
  });

  test('attachments trimmed out with old turns do not count', () async {
    final adapter = FixtureAdapter((_) => answer());
    await client(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            message(1000001),
            ChatMessage(role: 'assistant', content: 'x' * 8000),
            message(100),
          ],
        )
        .drain<void>();
    expect(adapter.requests, hasLength(1));
    expect((adapter.requests.single.data['messages'] as List), hasLength(2));
  });

  for (final detail in ['attachment_size', 'attachment_total_size']) {
    test('proxy $detail refusal is specific and never retried', () async {
      final adapter = FixtureAdapter(
        (_) => reply({
          'error': 'Invalid chat messages',
          'code': 'free_tier_bad_request',
          'reason': 'messages_invalid',
          'reason_detail': detail,
        }, status: 400),
      );
      await expectLater(
        client(adapter)
            .streamMessage(modelId: 'test', messages: [message(100)])
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>()
              .having((e) => e.rejectionReason, 'detail', detail)
              .having(
                (e) => e.userMessage,
                'visible explanation',
                AppLocalizationsEn().chatContextTooLarge,
              ),
        ),
      );
      expect(adapter.requests, hasLength(1));
      expect(
        logs.join(),
        contains('errorCode=provider_free_tier_attachment_limit'),
      );
      expect(logs.join(), contains('retryable=false'));
    });
  }
}
