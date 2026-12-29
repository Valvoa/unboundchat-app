// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../e2e/protocol/protocol.dart' show hex;

const _prefix = 'uc-multipart/1\n';
const _headSize = 17;
const _memberSize = 6;
const _maxHeads = 8;
const _maxPageEvents = 100;
const _maxEncodedLength = 984;
const _base64Alphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
final _nonBase64Url = RegExp(r'[^A-Za-z0-9_-]');

/// Reads optional connector metadata from an authenticated catch-up packet.
/// The returned flags use the original page indices, before cursor filtering.
Map<int, bool> hermesNotificationContinuations(
  Object? preview,
  List<Object?> events,
) {
  if (preview is! String || !preview.startsWith(_prefix)) return const {};
  final encoded = preview.substring(_prefix.length);
  final remainder = encoded.length % 4;
  if (encoded.isEmpty ||
      encoded.length > _maxEncodedLength ||
      remainder == 1 ||
      _nonBase64Url.hasMatch(encoded)) {
    return const {};
  }
  // The format omits padding. Reject non-zero padding bits before decoding
  // so malformed optional metadata cannot interrupt catch-up.
  final lastDigit = _base64Alphabet.indexOf(encoded[encoded.length - 1]);
  if (remainder == 2 && (lastDigit & 15) != 0 ||
      remainder == 3 && (lastDigit & 3) != 0) {
    return const {};
  }
  final bytes = base64Url.decode(base64Url.normalize(encoded));
  if (bytes.length < 2) return const {};
  final headCount = bytes[0];
  final memberCount = bytes[1];
  if (headCount < 1 ||
      headCount > _maxHeads ||
      memberCount < 1 ||
      memberCount > _maxPageEvents ||
      memberCount > events.length ||
      bytes.length != 2 + headCount * _headSize + memberCount * _memberSize) {
    return const {};
  }

  final heads = <({String id, int count})>[];
  var offset = 2;
  for (var index = 0; index < headCount; index++, offset += _headSize) {
    final id = _headId(bytes, offset);
    final count = bytes[offset + 16];
    if (count < 2 ||
        count > 64 ||
        heads.isNotEmpty && heads.last.id.compareTo(id) >= 0) {
      return const {};
    }
    heads.add((id: id, count: count));
  }

  final data = ByteData.sublistView(bytes);
  final flags = <int, bool>{};
  final usedHeads = <int>{};
  var previousIndex = -1;
  for (var member = 0; member < memberCount; member++, offset += _memberSize) {
    final address = data.getUint16(offset);
    final index = address >> 9;
    final headIndex = (address >> 6) & 7;
    final ordinal = (address & 63) + 1;
    if (index <= previousIndex ||
        index >= events.length ||
        headIndex >= heads.length) {
      return const {};
    }
    final head = heads[headIndex];
    final edges = data.getUint32(offset + 2);
    if (ordinal > head.count ||
        !_matchesMember(events[index], head, ordinal, edges)) {
      return const {};
    }
    flags[index] = ordinal > 1;
    usedHeads.add(headIndex);
    previousIndex = index;
  }
  return usedHeads.length == heads.length ? flags : const {};
}

String _headId(Uint8List bytes, int offset) {
  final id = hex(bytes.sublist(offset, offset + 16));
  return '${id.substring(0, 8)}-${id.substring(8, 12)}-'
      '${id.substring(12, 16)}-${id.substring(16, 20)}-${id.substring(20)}';
}

bool _matchesMember(
  Object? event,
  ({String id, int count}) head,
  int ordinal,
  int edges,
) {
  if (event is! Map ||
      event['direction'] != 'hermes_to_app' ||
      event['metadata'] is! Map ||
      event['metadata']['contentKind'] != 'text') {
    return false;
  }
  final expectedId = ordinal == 1 ? head.id : '${head.id}:$ordinal';
  final content = event['content'];
  final opener = edges >> 20;
  final closer = (edges >> 8) & 0xfff;
  final separator = (edges >> 5) & 7;
  return event['messageId'] == expectedId &&
      content is String &&
      opener + closer < content.length &&
      (edges & 31) == 0 &&
      separator <= 6 &&
      (ordinal != 1 || opener == 0 && separator == 0) &&
      (ordinal != head.count || closer == 0);
}
