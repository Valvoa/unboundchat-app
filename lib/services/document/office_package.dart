// SPDX-License-Identifier: MIT
part of 'agent_document_service.dart';

class _OfficeRelationship {
  const _OfficeRelationship({
    required this.id,
    required this.type,
    required this.target,
  });

  final String id;
  final String type;
  final String target;
}

/// Bounds for decoding untrusted Office ZIP packages. The row/column caps
/// applied later only bound reader output; these bound the decompression
/// work itself so an oversized or high-ratio (zip-bomb) package is rejected
/// before any XML is inflated or parsed.
const agentDocumentMaxOfficePackageBytes = 25 * 1024 * 1024;
const _maxOfficeArchiveDecompressedBytes = 100 * 1024 * 1024;
const _maxOfficeArchiveEntryCount = 4096;

enum _OfficePackageLimitReason { packageBytes, archiveEntries, expansion }

/// Distinct from plain [FormatException] (which the archive package's
/// ArchiveException extends) so limit rejections keep their message while
/// genuinely malformed packages still get the generic malformed-document
/// error instead of surfacing raw archive-library text.
class _OfficePackageLimitException extends FormatException with LoggableError {
  const _OfficePackageLimitException(super.message, this.reason);

  final _OfficePackageLimitReason reason;

  @override
  String get errorCode => switch (reason) {
    _OfficePackageLimitReason.packageBytes =>
      AppErrorCode.agentDocumentOfficePackageTooLarge,
    _OfficePackageLimitReason.archiveEntries =>
      AppErrorCode.agentDocumentOfficeEntryLimitExceeded,
    _OfficePackageLimitReason.expansion =>
      AppErrorCode.agentDocumentOfficeExpansionLimitExceeded,
  };
}

const _officePackageSizeRejection = _OfficePackageLimitException(
  'Document is too large to process. Maximum supported package size '
  'is 25 MB.',
  _OfficePackageLimitReason.packageBytes,
);
const _officeEntryCountRejection = _OfficePackageLimitException(
  'Document package contains too many entries to process safely.',
  _OfficePackageLimitReason.archiveEntries,
);
const _officeExpansionRejection = _OfficePackageLimitException(
  'Document package expands beyond the supported size and cannot be '
  'processed safely.',
  _OfficePackageLimitReason.expansion,
);

/// Meters the bytes a decoded package actually inflates to. [ArchiveFile.size]
/// is only the size the ZIP declares, which the package author controls, so
/// the declared-size gate in [_decodeArchive] can be a cheap first filter
/// only: the real byte count has to be bounded while it is being produced.
class _OfficeInflationBudget {
  _OfficeInflationBudget(this.limitBytes, this.onBytesInflated);

  final int limitBytes;
  final void Function(int byteCount)? onBytesInflated;
  final _meteredBytes = <ArchiveFile, int>{};
  var _totalBytes = 0;

  /// Bytes [file] may still inflate: never more than it declares, and never
  /// more than the package has left. Re-reading a metered entry spends no
  /// further budget.
  int allowanceFor(ArchiveFile file) {
    final metered = _meteredBytes[file];
    if (metered != null) return metered;
    final remaining = limitBytes - _totalBytes;
    final declared = file.size;
    return declared >= 0 && declared < remaining ? declared : remaining;
  }

  void meter(ArchiveFile file, int inflatedBytes) {
    if (_meteredBytes.containsKey(file)) return;
    _meteredBytes[file] = inflatedBytes;
    _totalBytes += inflatedBytes;
  }
}

/// Budgets stay attached to the decoded [Archive] so every read of the same
/// package shares one running total without threading it through the readers.
final _officeInflationBudgets = Expando<_OfficeInflationBudget>();

Archive _decodeArchive(List<int> bytes, _OfficeInflationBudget budget) {
  if (bytes.length > agentDocumentMaxOfficePackageBytes) {
    throw _officePackageSizeRejection;
  }
  switch (preflightOfficePackage(
    bytes,
    maxEntries: _maxOfficeArchiveEntryCount,
    maxExpandedBytes: budget.limitBytes,
  )) {
    case OfficePackagePreflightRejection.tooManyEntries:
      throw _officeEntryCountRejection;
    case OfficePackagePreflightRejection.expansionTooLarge:
      throw _officeExpansionRejection;
    case OfficePackagePreflightRejection.unsupportedEntry:
      throw const FormatException(
        'Document package contains an unsupported entry type.',
      );
    case OfficePackagePreflightRejection.malformedPackage:
      throw const FormatException();
    case null:
      break;
  }
  final archive = ZipDecoder().decodeBytes(bytes, verify: false);
  AgentDocumentService._archiveDecodeObservers[budget]?.call();
  if (archive.files.length > _maxOfficeArchiveEntryCount) {
    throw _officeEntryCountRejection;
  }
  var declaredSize = 0;
  for (final file in archive.files) {
    if (!file.isFile) continue;
    _rejectUnsupportedEntry(file);
    final size = file.size;
    if (size < 0 || size > _maxOfficeArchiveDecompressedBytes) {
      throw _officeExpansionRejection;
    }
    declaredSize += size;
    if (declaredSize > _maxOfficeArchiveDecompressedBytes) {
      throw _officeExpansionRejection;
    }
  }
  _officeInflationBudgets[archive] = budget;
  return archive;
}

/// Office packages only contain regular parts, stored or deflated. A symlink
/// or other special entry would make the package's meaning depend on the host
/// filesystem, and any other codec would sidestep the bounded inflater.
void _rejectUnsupportedEntry(ArchiveFile file) {
  const unixTypeMask = 0xf000;
  const unixRegularFile = 0x8000;
  final unixType = file.mode & unixTypeMask;
  if (file.isSymbolicLink || (unixType != 0 && unixType != unixRegularFile)) {
    throw const FormatException(
      'Document package contains an unsupported entry type.',
    );
  }
  final compression = file.compression;
  if (compression != null &&
      compression != CompressionType.none &&
      compression != CompressionType.deflate) {
    throw const FormatException(
      'Document package uses an unsupported compression method.',
    );
  }
}

/// Reads one entry without letting it allocate more than its budget allows.
/// [ArchiveFile.readBytes] inflates a deflated entry in full before any
/// caller can see its real size, so deflated entries go through a bounded
/// inflater instead; stored and already materialized entries cannot expand
/// past the package size [_decodeArchive] has accepted.
Uint8List? _readEntryBytes(Archive archive, ArchiveFile file) {
  final budget = _officeInflationBudgets[archive] ??= _OfficeInflationBudget(
    _maxOfficeArchiveDecompressedBytes,
    null,
  );
  final allowance = budget.allowanceFor(file);
  final content = file.rawContent;
  final bytes =
      content is ZipFile && content.compressionMethod == CompressionType.deflate
      ? _inflateWithinAllowance(content, allowance, budget.onBytesInflated)
      : file.readBytes();
  if (bytes == null) return null;
  if (bytes.length > allowance) throw _officeExpansionRejection;
  budget.meter(file, bytes.length);
  return bytes;
}

Uint8List _inflateWithinAllowance(
  ZipFile file,
  int allowance,
  void Function(int byteCount)? onBytesInflated,
) {
  final compressed = file.getStream(decompress: false).toUint8List();
  final inflated = BytesBuilder(copy: false);
  final sink = ZLibCodec(raw: true).decoder.startChunkedConversion(
    _AllowanceSink(allowance, inflated, onBytesInflated),
  );
  sink
    ..add(compressed)
    ..close();
  return inflated.takeBytes();
}

/// Stops the inflater on the first chunk that crosses the allowance, so a
/// package that understates its uncompressed sizes never gets to allocate
/// what it claimed it would not need.
class _AllowanceSink implements Sink<List<int>> {
  _AllowanceSink(this._allowance, this._inflated, this._onBytesInflated);

  final int _allowance;
  final BytesBuilder _inflated;
  final void Function(int byteCount)? _onBytesInflated;

  @override
  void add(List<int> chunk) {
    _onBytesInflated?.call(chunk.length);
    if (_inflated.length + chunk.length > _allowance) {
      throw _officeExpansionRejection;
    }
    _inflated.add(chunk);
  }

  @override
  void close() {}
}

Archive _decodeOfficeArchive(
  List<int> bytes,
  String formatLabel,
  _OfficeInflationBudget budget,
) {
  try {
    return _decodeArchive(bytes, budget);
  } on _OfficePackageLimitException {
    rethrow;
  } catch (_) {
    throw FormatException(
      'Malformed $formatLabel document: invalid ZIP package.',
    );
  }
}

List<int> _encodeArchive(Archive archive) {
  return ZipEncoder().encode(archive);
}

List<int> _encodeMaterializedArchive(Archive archive) {
  final materialized = Archive();
  for (final file in archive.files) {
    if (!file.isFile) {
      materialized.addFile(ArchiveFile.directory(file.name));
      continue;
    }
    materialized.addFile(
      ArchiveFile.bytes(file.name, _readEntryBytes(archive, file) ?? []),
    );
  }
  return _encodeArchive(materialized);
}

void _addString(Archive archive, String name, String content) {
  archive.addFile(ArchiveFile.string(name, content));
}

void _replaceString(Archive archive, String name, String content) {
  archive.addFile(ArchiveFile.string(name, content));
}

String _requiredText(Archive archive, String name) {
  final file = archive.findFile(name);
  if (file == null || !file.isFile) {
    throw FormatException('Missing $name.');
  }
  final bytes = _readEntryBytes(archive, file);
  if (bytes == null) throw FormatException('Missing bytes for $name.');
  return utf8.decode(bytes, allowMalformed: true);
}

// One part may occupy almost the entire 100 MiB inflation allowance. Keep that
// compatibility (including large worksheets), while explicitly bounding parser
// input in UTF-16 code units. UTF-8 decoding cannot produce more units than bytes.
const _maxOfficeXmlChars = _maxOfficeArchiveDecompressedBytes;

String _requiredOfficeText(Archive archive, String name, String formatLabel) {
  final file = archive.findFile(name);
  if (file == null || !file.isFile) {
    throw FormatException(
      'Malformed $formatLabel document: missing required part $name.',
    );
  }
  final bytes = _readEntryBytes(archive, file);
  if (bytes == null) {
    throw FormatException(
      'Malformed $formatLabel document: missing bytes for $name.',
    );
  }
  final text = utf8.decode(bytes, allowMalformed: true);
  if (text.length > _maxOfficeXmlChars) throw _officeExpansionRejection;
  return text;
}

XmlDocument _parseOfficeXml(Archive archive, String name, String formatLabel) {
  final xml = _requiredOfficeText(archive, name, formatLabel);
  try {
    return XmlDocument.parse(xml);
  } catch (_) {
    throw FormatException(
      'Malformed $formatLabel document: invalid XML in $name.',
    );
  }
}

XmlElement? _firstDescendant(XmlNode node, String localName) {
  for (final element in node.descendants.whereType<XmlElement>()) {
    if (element.name.local == localName) return element;
  }
  return null;
}

Iterable<XmlElement> _descendants(XmlNode node, String localName) {
  return node.descendants.whereType<XmlElement>().where(
    (element) => element.name.local == localName,
  );
}

XmlElement? _directChild(XmlElement element, String localName) {
  for (final child in element.childElements) {
    if (child.name.local == localName) return child;
  }
  return null;
}

List<XmlElement> _directChildElements(XmlElement element, String localName) {
  return element.childElements
      .where((child) => child.name.local == localName)
      .toList(growable: false);
}

String? _attr(XmlElement element, String localName) {
  for (final attr in element.attributes) {
    if (attr.name.local == localName || attr.name.qualified == localName) {
      return attr.value;
    }
  }
  return null;
}

String? _relationshipId(XmlElement element) {
  for (final attr in element.attributes) {
    if (attr.name.qualified == 'r:id' ||
        (attr.name.local == 'id' && attr.name.prefix == 'r')) {
      return attr.value;
    }
  }
  return null;
}

XmlAttribute _xmlAttr(String name, String value) {
  return XmlAttribute(XmlName.fromString(name), value);
}

XmlElement _xmlElement(
  String name, {
  Iterable<XmlAttribute> attributes = const [],
  Iterable<XmlNode> children = const [],
  bool isSelfClosing = false,
}) {
  return XmlElement(
    XmlName.fromString(name),
    attributes,
    children,
    isSelfClosing,
  );
}

void _replaceTextElementValues(
  List<XmlElement> textElements,
  String replacementText, {
  bool preserveXmlSpace = false,
}) {
  var offset = 0;
  for (var i = 0; i < textElements.length; i++) {
    final remaining = replacementText.length - offset;
    final isLast = i == textElements.length - 1;
    final existingLength = textElements[i].innerText.length;
    var take = isLast
        ? remaining
        : (existingLength < remaining ? existingLength : remaining);
    final boundary = offset + take;
    if (take > 0 &&
        boundary < replacementText.length &&
        replacementText.codeUnitAt(boundary - 1) >= 0xd800 &&
        replacementText.codeUnitAt(boundary - 1) <= 0xdbff &&
        replacementText.codeUnitAt(boundary) >= 0xdc00 &&
        replacementText.codeUnitAt(boundary) <= 0xdfff) {
      take++;
    }
    final value = take <= 0
        ? ''
        : replacementText.substring(offset, offset + take);
    offset += take < 0 ? 0 : take;
    textElements[i].children
      ..clear()
      ..add(XmlText(value));
    if (preserveXmlSpace) {
      _setXmlAttribute(textElements[i], 'xml:space', 'preserve');
    }
  }
}

void _setXmlAttribute(XmlElement element, String name, String value) {
  element.attributes.removeWhere(
    (attribute) =>
        attribute.name.qualified == name || attribute.name.local == name,
  );
  element.attributes.add(_xmlAttr(name, value));
}
