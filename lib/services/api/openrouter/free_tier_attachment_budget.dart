// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import '../../../core/errors/exceptions.dart';
import '../../file/image_compression_service.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'openrouter_errors.dart';

/// Encoded characters, including data-URL prefixes, across retained history.
/// Pinned against the Edge constants by the attachment budget regression test.
const freeTierMaxAttachmentDataChars = 1_000_000;
const freeTierMaxAggregateAttachmentChars = 1_500_000;

OpenRouterException _limit(String reason) => OpenRouterException(
  'Free-tier attachment limit exceeded',
  code: ApiErrorCode.freeTierAttachmentLimit,
  rejectionReason: reason,
);

/// Changes only the serialized request, after context trimming. Small images
/// keep their original bytes; larger ones share the remaining wire budget.
Future<void> fitFreeTierAttachments(List<Map<String, dynamic>> messages) async {
  final images = <Map>[];
  var fixed = 0;
  for (final message in messages) {
    final content = message['content'];
    if (content is! List) continue;
    for (final part in content.cast<Map>()) {
      if (part['type'] == 'file') throw _limit('content_part_type');
      if (part['type'] == 'image_url') {
        final image = part['image_url'] as Map;
        final url = image['url'] as String;
        if (url.startsWith('data:image/')) {
          images.add(image);
        } else {
          if (url.length > freeTierMaxAttachmentDataChars) {
            throw _limit('attachment_size');
          }
          fixed += url.length;
        }
      } else if (part['type'] == 'input_audio') {
        final length = ((part['input_audio'] as Map)['data'] as String).length;
        if (length > freeTierMaxAttachmentDataChars) {
          throw _limit('attachment_size');
        }
        fixed += length;
      }
    }
  }
  if (fixed > freeTierMaxAggregateAttachmentChars) {
    throw _limit('attachment_total_size');
  }
  // Water filling reserves small images at their actual size, making the
  // largest fair allowance available to each remaining image, including history.
  images.sort(
    (a, b) =>
        (a['url'] as String).length.compareTo((b['url'] as String).length),
  );
  final originals = {for (final image in images) image: image['url'] as String};
  var remaining = freeTierMaxAggregateAttachmentChars - fixed;
  if (remaining == 0 && images.isNotEmpty) {
    throw _limit('attachment_total_size');
  }
  final minimumImages = <Map>{};
  final resized = <Map>{};
  final stopwatch = Stopwatch()..start();
  for (var i = 0; i < images.length; i++) {
    final image = images[i];
    final url = image['url'] as String;
    final allowance = math.min(
      freeTierMaxAttachmentDataChars,
      math.max(0, remaining ~/ (images.length - i)),
    );
    if (url.length > allowance) {
      image['url'] = await _resize(url, allowance);
      if ((image['url'] as String).length > allowance) minimumImages.add(image);
      resized.add(image);
    }
    remaining -= (image['url'] as String).length;
  }
  // A high-detail image may need more than its fair share even at the smallest
  // step. Reclaim space from other images before refusing a feasible request.
  for (final image in images) {
    if (remaining >= 0) break;
    if (minimumImages.contains(image)) continue;
    final current = image['url'] as String;
    final replacement = await _resize(
      originals[image]!,
      math.max(0, current.length + remaining),
    );
    if (replacement.length < current.length) {
      image['url'] = replacement;
      remaining += current.length - replacement.length;
      resized.add(image);
    }
  }
  if (images.any(
    (image) => (image['url'] as String).length > freeTierMaxAttachmentDataChars,
  )) {
    throw _limit('attachment_size');
  }
  if (remaining < 0) throw _limit('attachment_total_size');
  if (resized.isNotEmpty) {
    AppLogger.instance.event(
      LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('free_tier_attachments'),
        'phase': LogValue.token('images_resized'),
        'count': LogValue.count(resized.length),
        'durationMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
  }
}

Future<String> _resize(String url, int allowance) async {
  const prefix = 'data:image/jpeg;base64,';
  if (!url.startsWith('data:image/') || !url.contains(';base64,')) {
    throw _limit('attachment_total_size');
  }
  try {
    final bytes = base64Decode(url.substring(url.indexOf(',') + 1));
    final output = await ImageCompressionService().compressBytesForBudget(
      bytes,
      maxBytes: math.max(0, ((allowance - prefix.length) ~/ 4) * 3),
    );
    return '$prefix${base64Encode(output)}';
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('free_tier_attachments'),
        'phase': LogValue.token('resize_failed'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          AppErrorCode.providerFreeTierAttachmentLimit,
        ),
      },
    );
    // streamMessage owns the terminal refusal and its visible explanation.
    throw _limit(
      url.length > freeTierMaxAttachmentDataChars
          ? 'attachment_size'
          : 'attachment_total_size',
    );
  }
}
