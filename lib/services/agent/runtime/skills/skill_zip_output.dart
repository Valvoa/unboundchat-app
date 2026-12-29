// SPDX-License-Identifier: MIT
part of 'skill_package_io.dart';

final class _SkillZipOutput extends OutputStream {
  static const _deflateWindowBytes = 32 * 1024;

  _SkillZipOutput({required this.maxBytes})
    : _builder = BytesBuilder(copy: false),
      super(byteOrder: ByteOrder.littleEndian);

  final int maxBytes;
  final BytesBuilder _builder;
  Uint8List _collectionChunk = Uint8List(32 * 1024);
  int _collectionLength = 0;
  final Uint8List _window = Uint8List(_deflateWindowBytes);
  int _length = 0;
  int _crcState = 0xffffffff;
  int _windowLength = 0;
  int _windowWriteIndex = 0;

  @override
  int get length => _length;

  int get crc32 => _crcState ^ 0xffffffff;

  @override
  void clear() {
    _builder.clear();
    _collectionLength = 0;
    _length = 0;
    _crcState = 0xffffffff;
    _windowLength = 0;
    _windowWriteIndex = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _checkCanWrite(1);
    final byte = value & 0xff;
    _collectionChunk[_collectionLength++] = byte;
    if (_collectionLength == _collectionChunk.length) {
      _builder.add(_collectionChunk);
      _collectionChunk = Uint8List(32 * 1024);
      _collectionLength = 0;
    }
    _crcState = getCrc32Byte(_crcState, byte);
    _addToWindow(byte);
    _length++;
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final byteCount = length ?? bytes.length;
    _checkCanWrite(byteCount);
    _flushCollectedBytes();
    if (byteCount == bytes.length) {
      _builder.add(bytes);
    } else {
      _builder.add(bytes.take(byteCount).toList(growable: false));
    }
    for (var index = 0; index < byteCount; index++) {
      final byte = bytes[index] & 0xff;
      _crcState = getCrc32Byte(_crcState, byte);
      _addToWindow(byte);
      _length++;
    }
  }

  @override
  void writeStream(InputStream stream) {
    while (!stream.isEOS) {
      final chunkLength = stream.length > 64 * 1024 ? 64 * 1024 : stream.length;
      if (chunkLength == 0) break;
      writeBytes(stream.readBytes(chunkLength).toUint8List());
    }
  }

  @override
  Uint8List getBytes() => takeBytes();

  Uint8List takeBytes() {
    _flushCollectedBytes();
    return _builder.takeBytes();
  }

  // BytesBuilder(copy: false).addByte allocates a separate list for each byte.
  // Collect the inflater's single-byte writes in fixed chunks instead.
  void _flushCollectedBytes() {
    if (_collectionLength == 0) return;
    _builder.add(Uint8List.sublistView(_collectionChunk, 0, _collectionLength));
    _collectionChunk = Uint8List(32 * 1024);
    _collectionLength = 0;
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final absoluteStart = start < 0 ? _length + start : start;
    final absoluteEnd = end == null
        ? _length
        : end < 0
        ? _length + end
        : end;
    final oldestAvailable = _length - _windowLength;
    if (absoluteStart < oldestAvailable ||
        absoluteStart > absoluteEnd ||
        absoluteEnd > _length) {
      throw RangeError.range(
        absoluteStart,
        oldestAvailable,
        absoluteEnd,
        'start',
      );
    }
    final result = Uint8List(absoluteEnd - absoluteStart);
    final oldestIndex =
        (_windowWriteIndex - _windowLength) % _deflateWindowBytes;
    for (var index = 0; index < result.length; index++) {
      final windowOffset = absoluteStart - oldestAvailable + index;
      result[index] =
          _window[(oldestIndex + windowOffset) % _deflateWindowBytes];
    }
    return result;
  }

  void _checkCanWrite(int byteCount) {
    if (byteCount < 0 || byteCount > maxBytes - _length) {
      throw const FormatException('Skill ZIP expansion exceeds limits.');
    }
  }

  void _addToWindow(int byte) {
    _window[_windowWriteIndex] = byte;
    _windowWriteIndex = (_windowWriteIndex + 1) % _deflateWindowBytes;
    if (_windowLength < _deflateWindowBytes) _windowLength++;
  }
}
