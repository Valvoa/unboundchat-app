// SPDX-License-Identifier: MIT
part of 'backup_file_service.dart';

// Archive extraction owns this sink's declared-size capacity contract.
// Keep collection and capacity enforcement together, separate from file I/O.
final class _BoundedArchiveOutput extends OutputStream {
  _BoundedArchiveOutput(this.maximumLength)
    : super(byteOrder: ByteOrder.littleEndian);

  final int maximumLength;
  final BytesBuilder _bytes = BytesBuilder(copy: false);
  var _length = 0;

  @override
  int get length => _length;

  void _requireCapacity(int additionalLength) {
    if (additionalLength < 0 || _length + additionalLength > maximumLength) {
      throw const BackupException(
        'Backup archive entry expanded beyond its declared size',
        BackupErrorType.corruptedBackup,
      );
    }
  }

  @override
  void clear() {
    _bytes.clear();
    _length = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _requireCapacity(1);
    _bytes.addByte(value);
    _length++;
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    if (count > bytes.length) {
      throw RangeError.range(count, 0, bytes.length, 'length');
    }
    _requireCapacity(count);
    _bytes.add(count == bytes.length ? bytes : bytes.sublist(0, count));
    _length += count;
  }

  @override
  void writeStream(InputStream stream) {
    while (!stream.isEOS) {
      final chunkLength = stream.length > 64 * 1024 ? 64 * 1024 : stream.length;
      writeBytes(stream.readBytes(chunkLength).toUint8List());
    }
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final bytes = _bytes.toBytes();
    return Uint8List.sublistView(bytes, start, end);
  }
}
