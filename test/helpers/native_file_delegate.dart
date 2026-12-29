// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Forwards native file behavior so a fixture overrides only its exact fault.
/// It does not replace the filesystem or infer settlement from a thrown call.
class NativeFileDelegate implements File {
  NativeFileDelegate(this.native);
  final File native;
  @override
  String get path => native.path;
  @override
  Uri get uri => native.uri;
  @override
  bool get isAbsolute => native.isAbsolute;
  @override
  File get absolute => native.absolute;
  @override
  Directory get parent => native.parent;
  @override
  Future<bool> exists() => native.exists();
  @override
  bool existsSync() => native.existsSync();
  @override
  Future<FileStat> stat() => native.stat();
  @override
  FileStat statSync() => native.statSync();
  @override
  Future<String> resolveSymbolicLinks() => native.resolveSymbolicLinks();
  @override
  String resolveSymbolicLinksSync() => native.resolveSymbolicLinksSync();
  @override
  Stream<FileSystemEvent> watch({
    int events = FileSystemEvent.all,
    bool recursive = false,
  }) => native.watch(events: events, recursive: recursive);
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      native.create(recursive: recursive, exclusive: exclusive);
  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      native.createSync(recursive: recursive, exclusive: exclusive);
  @override
  Future<File> rename(String newPath) => native.rename(newPath);
  @override
  File renameSync(String newPath) => native.renameSync(newPath);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      native.delete(recursive: recursive);
  @override
  void deleteSync({bool recursive = false}) =>
      native.deleteSync(recursive: recursive);
  @override
  Future<File> copy(String newPath) => native.copy(newPath);
  @override
  File copySync(String newPath) => native.copySync(newPath);
  @override
  Future<int> length() => native.length();
  @override
  int lengthSync() => native.lengthSync();
  @override
  Future<DateTime> lastAccessed() => native.lastAccessed();
  @override
  DateTime lastAccessedSync() => native.lastAccessedSync();
  @override
  Future<void> setLastAccessed(DateTime time) async {
    await native.setLastAccessed(time);
  }

  @override
  void setLastAccessedSync(DateTime time) => native.setLastAccessedSync(time);
  @override
  Future<DateTime> lastModified() => native.lastModified();
  @override
  DateTime lastModifiedSync() => native.lastModifiedSync();
  @override
  Future<void> setLastModified(DateTime time) async {
    await native.setLastModified(time);
  }

  @override
  void setLastModifiedSync(DateTime time) => native.setLastModifiedSync(time);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      native.open(mode: mode);
  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      native.openSync(mode: mode);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      native.openRead(start, end);
  @override
  IOSink openWrite({
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
  }) => native.openWrite(mode: mode, encoding: encoding);
  @override
  Future<Uint8List> readAsBytes() => native.readAsBytes();
  @override
  Uint8List readAsBytesSync() => native.readAsBytesSync();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      native.readAsString(encoding: encoding);
  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      native.readAsStringSync(encoding: encoding);
  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      native.readAsLines(encoding: encoding);
  @override
  List<String> readAsLinesSync({Encoding encoding = utf8}) =>
      native.readAsLinesSync(encoding: encoding);
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => native.writeAsBytes(bytes, mode: mode, flush: flush);
  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => native.writeAsBytesSync(bytes, mode: mode, flush: flush);
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => native.writeAsString(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );
  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => native.writeAsStringSync(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );
}

/// Keeps a captured real byte descriptor while overriding one owned operation.
class NativeRandomAccessFileDelegate implements RandomAccessFile {
  NativeRandomAccessFileDelegate(this.native);
  final RandomAccessFile native;
  @override
  String get path => native.path;
  @override
  Future<void> close() => native.close();
  @override
  void closeSync() => native.closeSync();
  @override
  Future<int> readByte() => native.readByte();
  @override
  int readByteSync() => native.readByteSync();
  @override
  Future<Uint8List> read(int count) => native.read(count);
  @override
  Uint8List readSync(int count) => native.readSync(count);
  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) =>
      native.readInto(buffer, start, end);
  @override
  int readIntoSync(List<int> buffer, [int start = 0, int? end]) =>
      native.readIntoSync(buffer, start, end);
  @override
  Future<RandomAccessFile> writeByte(int value) => native.writeByte(value);
  @override
  int writeByteSync(int value) => native.writeByteSync(value);
  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) => native.writeFrom(buffer, start, end);
  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) =>
      native.writeFromSync(buffer, start, end);
  @override
  Future<RandomAccessFile> writeString(
    String value, {
    Encoding encoding = utf8,
  }) => native.writeString(value, encoding: encoding);
  @override
  void writeStringSync(String value, {Encoding encoding = utf8}) =>
      native.writeStringSync(value, encoding: encoding);
  @override
  Future<int> position() => native.position();
  @override
  int positionSync() => native.positionSync();
  @override
  Future<RandomAccessFile> setPosition(int position) =>
      native.setPosition(position);
  @override
  void setPositionSync(int position) => native.setPositionSync(position);
  @override
  Future<RandomAccessFile> truncate(int length) => native.truncate(length);
  @override
  void truncateSync(int length) => native.truncateSync(length);
  @override
  Future<int> length() => native.length();
  @override
  int lengthSync() => native.lengthSync();
  @override
  Future<RandomAccessFile> flush() => native.flush();
  @override
  void flushSync() => native.flushSync();
  @override
  Future<RandomAccessFile> lock([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) => native.lock(mode, start, end);
  @override
  void lockSync([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) => native.lockSync(mode, start, end);
  @override
  Future<RandomAccessFile> unlock([int start = 0, int end = -1]) =>
      native.unlock(start, end);
  @override
  void unlockSync([int start = 0, int end = -1]) =>
      native.unlockSync(start, end);
}
