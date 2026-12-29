// SPDX-License-Identifier: MIT
/// Checks untrusted Office ZIP metadata before the archive decoder can inflate
/// special entries outside the document reader's bounded inflater.
library;

import 'package:archive/archive.dart';

/// Reasons an Office package cannot safely enter the ZIP decoder.
enum OfficePackagePreflightRejection {
  /// The directory cannot describe a complete, single-volume package.
  malformedPackage,

  /// The package has more parts than the reader can safely process.
  tooManyEntries,

  /// Declared expanded sizes exceed the reader's byte budget.
  expansionTooLarge,

  /// A part uses a special file type, encryption, or an unsupported codec.
  unsupportedEntry,
}

/// Reads ZIP metadata without inflating entry contents.
///
/// [ZipDecoder] eagerly inflates unix symlinks, before the document reader's
/// bounded inflater can intervene. This scan rejects those entries first and
/// checks declared sizes against [maxExpandedBytes] and counts against
/// [maxEntries]. Malformed input returns a rejection rather than throwing.
OfficePackagePreflightRejection? preflightOfficePackage(
  List<int> bytes, {
  required int maxEntries,
  required int maxExpandedBytes,
}) {
  try {
    final directory = ZipDirectory()..read(InputMemoryStream(bytes));
    if (directory.filePosition < 0 ||
        directory.numberOfThisDisk != 0 ||
        directory.diskWithTheStartOfTheCentralDirectory != 0 ||
        directory.fileHeaders.length !=
            directory.totalCentralDirectoryEntries) {
      return OfficePackagePreflightRejection.malformedPackage;
    }
    if (directory.fileHeaders.length > maxEntries) {
      return OfficePackagePreflightRejection.tooManyEntries;
    }
    var expandedBytes = 0;
    for (final header in directory.fileHeaders) {
      final unixHost = header.versionMadeBy >> 8 == 3;
      final unixType = (header.externalFileAttributes >> 16) & 0xf000;
      // The decoder inflates symlinks even when their names look like folders.
      if (unixHost &&
          unixType != 0 &&
          unixType != 0x8000 &&
          unixType != 0x4000) {
        return OfficePackagePreflightRejection.unsupportedEntry;
      }
      if (header.filename.endsWith('/') || header.filename.endsWith('\\')) {
        continue;
      }
      if ((unixHost && unixType != 0 && unixType != 0x8000) ||
          (header.compressionMethod != 0 && header.compressionMethod != 8) ||
          header.generalPurposeBitFlag & 0x1 != 0) {
        return OfficePackagePreflightRejection.unsupportedEntry;
      }
      final size = header.uncompressedSize;
      if (size < 0 || size > maxExpandedBytes) {
        return OfficePackagePreflightRejection.expansionTooLarge;
      }
      expandedBytes += size;
      if (expandedBytes > maxExpandedBytes) {
        return OfficePackagePreflightRejection.expansionTooLarge;
      }
    }
    return null;
    // log-hygiene: ignore rejection surfaces through _decodeOfficeArchive.
  } catch (error) {
    return OfficePackagePreflightRejection.malformedPackage;
  }
}
