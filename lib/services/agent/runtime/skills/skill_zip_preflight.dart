// SPDX-License-Identifier: MIT
part of 'skill_package_io.dart';

// Parse fixed ZIP metadata ourselves: ZipDirectory trusts the entry count and
// can allocate every central record before callers get a chance to bound it.
List<_SkillZipEntry> _preflightSkillZip(Uint8List bytes) {
  if (bytes.length > SkillPackageIo.maxArchiveBytes || bytes.length < 22) {
    throw const FormatException('Invalid skill ZIP size.');
  }
  final data = ByteData.sublistView(bytes);
  int u16(int at) => data.getUint16(at, Endian.little);
  int u32(int at) => data.getUint32(at, Endian.little);
  var end = -1;
  for (
    var at = bytes.length - 22;
    at >= 0 && at >= bytes.length - 65557;
    at--
  ) {
    if (u32(at) == 0x06054b50 && at + 22 + u16(at + 20) == bytes.length) {
      end = at;
      break;
    }
  }
  if (end < 0) {
    throw const FormatException('Missing ZIP directory.');
  }
  final count = u16(end + 10);
  final size = u32(end + 12);
  final start = u32(end + 16);
  if (u16(end + 4) != 0 ||
      u16(end + 6) != 0 ||
      u16(end + 8) != count ||
      count == 0xffff ||
      size == 0xffffffff ||
      start == 0xffffffff) {
    throw const FormatException(
      'Multi-volume and ZIP64 skills are unsupported.',
    );
  }
  if (count > 400 || size > 1048576 || start + size != end) {
    throw const FormatException('Skill ZIP directory exceeds limits.');
  }
  final names = <String>{};
  final entries = <_SkillZipEntry>[];
  final ranges = <(int, int)>[];
  var offset = start;
  var files = 0;
  var total = 0;
  for (var index = 0; index < count; index++) {
    if (offset + 46 > end || u32(offset) != 0x02014b50) {
      throw const FormatException('Invalid ZIP directory record.');
    }
    final flags = u16(offset + 8);
    final method = u16(offset + 10);
    final crc = u32(offset + 16);
    final compressed = u32(offset + 20);
    final expanded = u32(offset + 24);
    final nameLength = u16(offset + 28);
    final extraLength = u16(offset + 30);
    final commentLength = u16(offset + 32);
    final attributes = u32(offset + 38);
    final local = u32(offset + 42);
    final next = offset + 46 + nameLength + extraLength + commentLength;
    if (next > end ||
        nameLength == 0 ||
        u16(offset + 34) != 0 ||
        compressed == 0xffffffff ||
        expanded == 0xffffffff ||
        local == 0xffffffff) {
      throw const FormatException('Invalid or unsupported ZIP entry.');
    }
    // Permit data descriptors, UTF-8 and ordinary deflate tuning bits only.
    if ((flags & ~0x080e) != 0 || (method != 0 && method != 8)) {
      throw const FormatException('Unsupported ZIP compression or encryption.');
    }
    final rawName = Uint8List.sublistView(
      bytes,
      offset + 46,
      offset + 46 + nameLength,
    );
    final name = _skillZipName(rawName).replaceAll('\\', '/');
    final directory = name.endsWith('/');
    final path = directory ? name.substring(0, name.length - 1) : name;
    if (path.isEmpty ||
        path.contains(':') ||
        path.codeUnits.any((unit) => unit < 32 || unit == 127) ||
        path
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const FormatException('Invalid skill ZIP path.');
    }
    if (!names.add(path)) {
      throw const FormatException('Duplicate skill ZIP path.');
    }
    final unixType = (attributes >> 16) & 0xf000;
    if ((unixType != 0 && unixType != 0x8000 && unixType != 0x4000) ||
        (unixType == 0x4000 && !directory) ||
        (unixType == 0x8000 && directory) ||
        ((attributes & 0x10) != 0 && !directory)) {
      throw const FormatException(
        'Skill ZIP cannot contain links or special files.',
      );
    }
    _checkSkillZipExtra(bytes, offset + 46 + nameLength, extraLength);
    if (local + 30 > start ||
        u32(local) != 0x04034b50 ||
        u16(local + 6) != flags ||
        u16(local + 8) != method) {
      throw const FormatException('Inconsistent ZIP local header.');
    }
    final localNameLength = u16(local + 26);
    final localExtraLength = u16(local + 28);
    final contentStart = local + 30 + localNameLength + localExtraLength;
    final contentEnd = contentStart + compressed;
    if (contentEnd > start || localNameLength != nameLength) {
      throw const FormatException('Invalid ZIP content range.');
    }
    for (var i = 0; i < nameLength; i++) {
      if (bytes[local + 30 + i] != rawName[i]) {
        throw const FormatException('Inconsistent ZIP entry name.');
      }
    }
    _checkSkillZipExtra(bytes, local + 30 + localNameLength, localExtraLength);
    if ((flags & 8) == 0 &&
        (u32(local + 14) != crc ||
            u32(local + 18) != compressed ||
            u32(local + 22) != expanded)) {
      throw const FormatException('Inconsistent ZIP entry sizes or checksum.');
    }
    ranges.add((local, contentEnd));
    if (directory) {
      if (expanded != 0 || crc != 0) {
        throw const FormatException('Nonempty ZIP directory.');
      }
    } else {
      files++;
      total += expanded;
      if (files > SkillPackageIo.maxFileCount ||
          expanded > 1048576 ||
          total > SkillPackageIo.maxTotalTextBytes) {
        throw const FormatException('Skill ZIP exceeds file limits.');
      }
    }
    entries.add(
      _SkillZipEntry(
        path,
        contentStart,
        compressed,
        expanded,
        crc,
        method,
        directory,
      ),
    );
    offset = next;
  }
  if (offset != end) {
    throw const FormatException('Inconsistent ZIP entry count.');
  }
  ranges.sort((a, b) => a.$1.compareTo(b.$1));
  for (var i = 1; i < ranges.length; i++) {
    if (ranges[i].$1 < ranges[i - 1].$2) {
      throw const FormatException('Overlapping ZIP entries.');
    }
  }
  // At most 100 regular entries. Build each prefix once rather than repeatedly
  // joining every ancestor of a maliciously deep (but metadata-bounded) name.
  final prefixes = entries
      .where((entry) => !entry.directory)
      .map((entry) => '${entry.path}/')
      .toList(growable: false);
  for (final entry in entries) {
    if (prefixes.any(entry.path.startsWith)) {
      throw const FormatException('Conflicting ZIP file and directory.');
    }
  }
  return entries;
}

String _skillZipName(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw const FormatException('Invalid ZIP entry name encoding.');
  }
}

void _checkSkillZipExtra(Uint8List bytes, int start, int length) {
  final view = ByteData.sublistView(bytes);
  final end = start + length;
  while (start < end) {
    if (start + 4 > end) {
      throw const FormatException('Invalid ZIP extra field.');
    }
    final type = view.getUint16(start, Endian.little);
    final size = view.getUint16(start + 2, Endian.little);
    if (type == 1) throw const FormatException('ZIP64 skills are unsupported.');
    start += 4 + size;
    if (start > end) throw const FormatException('Invalid ZIP extra field.');
  }
}

final class _SkillZipEntry {
  const _SkillZipEntry(
    this.path,
    this.start,
    this.compressed,
    this.expanded,
    this.crc,
    this.method,
    this.directory,
  );
  final String path;
  final int start;
  final int compressed;
  final int expanded;
  final int crc;
  final int method;
  final bool directory;
}

Map<String, String> _inflateSkillZip(Uint8List bytes) {
  final headers = _preflightSkillZip(bytes);
  final entries = <String, String>{};
  var total = 0;
  for (final header in headers) {
    final allowance = SkillPackageIo.maxTotalTextBytes - total;
    final output = _SkillZipOutput(
      maxBytes: header.expanded < allowance ? header.expanded : allowance,
    );
    final input = InputMemoryStream(
      bytes,
      offset: header.start,
      length: header.compressed,
    );
    if (header.method == 0) {
      output.writeStream(input);
    } else {
      Inflate.stream(input, output: output);
    }
    if (!input.isEOS ||
        output.length != header.expanded ||
        output.crc32 != header.crc) {
      throw const FormatException('Invalid ZIP content size or checksum.');
    }
    total += output.length;
    if (!header.directory) {
      entries[header.path] = utf8.decode(output.takeBytes());
    }
  }
  return entries;
}
