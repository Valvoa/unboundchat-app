// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

/// How many entries one listing shows.
///
/// Admitted archives retain truthful counts and size totals past this point;
/// only the displayed rows stop.
const int mediaPreviewArchiveEntryLimit = 2000;

/// One member of a zip, as it is displayed — never as a path.
final class MediaPreviewArchiveEntry {
  const MediaPreviewArchiveEntry({
    required this.displayPath,
    required this.name,
    required this.depth,
    required this.sizeBytes,
    required this.isDirectory,
  });

  /// The sanitised whole path, for a screen reader and for a wide viewport.
  final String displayPath;

  /// The last segment, which is what the row shows first.
  final String name;

  /// How deep the entry sits, for indentation only.
  final int depth;

  /// Declared uncompressed size. Declared, because nothing is inflated to
  /// check it — an archive listing must never trust a number enough to
  /// allocate it.
  final int sizeBytes;

  final bool isDirectory;
}

/// A zip's central directory, read and nothing more.
final class MediaPreviewArchiveListing {
  const MediaPreviewArchiveListing({
    required this.entries,
    required this.totalEntries,
    required this.totalUncompressedBytes,
  });

  /// At most [mediaPreviewArchiveEntryLimit] rows.
  final List<MediaPreviewArchiveEntry> entries;

  /// Every member the directory declares, including the ones not listed.
  final int totalEntries;

  /// Sum of the declared uncompressed sizes of every member.
  final int totalUncompressedBytes;

  bool get truncated => totalEntries > entries.length;
}

/// Admission bounds apply before decoding any member name. ZIP64 and split
/// archives are handed off rather than partially listed with misleading totals.
const int mediaPreviewArchiveHeaderLimit = 10000;
const int mediaPreviewArchiveDirectoryByteLimit = 4 * 1024 * 1024;

/// Lists only an admitted central directory; never inflates or writes members.
/// The route owns diagnostics for null results and uses off-isolate parsing.
MediaPreviewArchiveListing? readZipListing(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  int u16(int offset) => data.getUint16(offset, Endian.little);
  int u32(int offset) => data.getUint32(offset, Endian.little);
  // The EOCD must end at EOF (including its bounded comment). Never search
  // member data or accept a directory-shaped substring as an archive.
  var end = -1;
  for (
    var pos = bytes.length - 22;
    pos >= 0 && pos >= bytes.length - 22 - 65535;
    pos--
  ) {
    if (u32(pos) == 0x06054b50 && pos + 22 + u16(pos + 20) == bytes.length) {
      end = pos;
      break;
    }
  }
  if (end < 0 || u16(end + 4) != 0 || u16(end + 6) != 0) return null;
  final count = u16(end + 10);
  final length = u32(end + 12);
  final offset = u32(end + 16);
  if (count == 0 ||
      count > mediaPreviewArchiveHeaderLimit ||
      u16(end + 8) != count ||
      length > mediaPreviewArchiveDirectoryByteLimit ||
      offset + length != end) {
    return null;
  }

  // Scan fixed headers first. A forged EOCD count cannot bypass admission,
  // and no filename strings or header collection exist until this succeeds.
  var cursor = offset;
  for (var index = 0; index < count; index++) {
    if (cursor + 46 > end || u32(cursor) != 0x02014b50) return null;
    if (u16(cursor + 34) != 0 ||
        u32(cursor + 24) == 0xffffffff ||
        u32(cursor + 20) == 0xffffffff ||
        u32(cursor + 42) == 0xffffffff) {
      return null;
    }
    cursor += 46 + u16(cursor + 28) + u16(cursor + 30) + u16(cursor + 32);
    if (cursor > end) return null;
  }
  if (cursor != end) return null;

  var total = 0;
  final entries = <MediaPreviewArchiveEntry>[];
  cursor = offset;
  for (var index = 0; index < count; index++) {
    final size = u32(cursor + 24);
    total += size;
    final nameLength = u16(cursor + 28);
    if (entries.length < mediaPreviewArchiveEntryLimit) {
      final nameBytes = bytes.sublist(cursor + 46, cursor + 46 + nameLength);
      final raw = utf8.decode(nameBytes, allowMalformed: true);
      final path = sanitizeArchiveEntryName(raw);
      final segments = path.split('/');
      entries.add(
        MediaPreviewArchiveEntry(
          displayPath: path,
          name: segments.last,
          depth: segments.length - 1,
          sizeBytes: size,
          isDirectory: raw.endsWith('/') || raw.endsWith(r'\'),
        ),
      );
    }
    cursor += 46 + nameLength + u16(cursor + 30) + u16(cursor + 32);
  }
  return MediaPreviewArchiveListing(
    entries: entries,
    totalEntries: count,
    totalUncompressedBytes: total,
  );
}

/// Whether [rune] must never reach a laid-out string.
///
/// The C0 controls and DEL, plus the bidirectional marks, overrides and
/// isolates — the characters that let `evil.txt` paint itself as `evil.exe`.
/// Written as code points rather than as a literal class so this source file
/// contains none of them itself.
bool _isUnsafeForDisplay(int rune) =>
    rune <= 0x1f ||
    rune == 0x7f ||
    rune == 0x200e ||
    rune == 0x200f ||
    (rune >= 0x202a && rune <= 0x202e) ||
    (rune >= 0x2066 && rune <= 0x2069);

/// Turns a stored member name into something that is only ever text.
///
/// A zip is an attacker-controlled index: a member can be called `../../etc`,
/// can carry a drive letter, and can hide its real extension behind a
/// right-to-left override. None of that is allowed to reach a path API, and
/// none of it is allowed to lie on screen either, so traversal and root
/// segments are dropped and bidi/control characters are replaced.
String sanitizeArchiveEntryName(String raw) {
  final buffer = StringBuffer();
  for (final rune in raw.runes) {
    if (rune == 0x5c) {
      buffer.writeCharCode(0x2f);
    } else {
      buffer.writeCharCode(_isUnsafeForDisplay(rune) ? 0xfffd : rune);
    }
  }
  final flattened = buffer.toString();
  final segments = <String>[];
  for (final segment in flattened.split('/')) {
    final trimmed = segment.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') continue;
    // A Windows drive or UNC prefix is not a name either.
    if (RegExp('^[A-Za-z]:\$').hasMatch(trimmed)) continue;
    segments.add(trimmed);
  }
  return segments.isEmpty ? '\u{FFFD}' : segments.join('/');
}
