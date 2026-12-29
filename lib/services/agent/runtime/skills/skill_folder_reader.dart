// SPDX-License-Identifier: MIT
part of 'skill_package_io.dart';

Future<SkillPackage> _readSkillFolder(Directory selected) async {
  if (await FileSystemEntity.type(selected.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw const FormatException(
      'Skill folder must be a directory without links.',
    );
  }
  // Platform aliases above the selected directory (for example macOS /var)
  // are resolved once. The selected root itself and all descendants reject links.
  final root = await selected.resolveSymbolicLinks();
  final pending = <Directory>[Directory(root)];
  final entries = <String, String>{};
  var metadataCount = 0;
  var pathBytes = 0;
  var total = 0;
  while (pending.isNotEmpty) {
    final directory = pending.removeLast();
    await _admitSkillFolderPath(
      root,
      directory.path,
      FileSystemEntityType.directory,
    );
    await for (final entity in directory.list(followLinks: false)) {
      metadataCount++;
      pathBytes += entity.path.length;
      if (metadataCount > 400 || pathBytes > 1048576) {
        throw const FormatException('Skill folder metadata exceeds limits.');
      }
      if (entity is Link) {
        throw const FormatException('Skill folders cannot contain links.');
      }
      if (entity is Directory) {
        await _admitSkillFolderPath(
          root,
          entity.path,
          FileSystemEntityType.directory,
        );
        pending.add(entity);
        continue;
      }
      if (entity is! File) {
        throw const FormatException(
          'Skill folders cannot contain special files.',
        );
      }
      await _admitSkillFolderPath(root, entity.path, FileSystemEntityType.file);
      final relative = entity.path
          .substring(root.length + 1)
          .replaceAll('\\', '/');
      const SkillPackageIo()._checkPath(relative);
      if (entries.length >= SkillPackageIo.maxFileCount ||
          entries.containsKey(relative)) {
        throw const FormatException('Too many or duplicate skill files.');
      }
      // Native directory enumeration uses File.fromRawPath, which bypasses
      // IOOverrides. Admit its path, then own the read through the File factory.
      final bytes = await _readSkillFolderFile(
        File(entity.path),
        remainingTotal: SkillPackageIo.maxTotalTextBytes - total,
      );
      // The reader accounts for the actual chunks before retaining them. Commit
      // that same byte count before decoding or admitting another file.
      total += bytes.length;
      await _admitSkillFolderPath(root, entity.path, FileSystemEntityType.file);
      entries[relative] = utf8.decode(bytes);
    }
  }
  await _admitSkillFolderPath(root, root, FileSystemEntityType.directory);
  return const SkillPackageIo()._package(entries);
}

Future<void> _admitSkillFolderPath(
  String root,
  String path,
  FileSystemEntityType expected,
) async {
  final separator = Platform.pathSeparator;
  if (path != root && !path.startsWith('$root$separator')) {
    throw const FormatException('Skill file escaped its selected folder.');
  }
  var current = root;
  final parts = path == root
      ? <String>[]
      : path.substring(root.length + 1).split(separator);
  for (var index = -1; index < parts.length; index++) {
    if (index >= 0) current = '$current$separator${parts[index]}';
    final wanted = index == parts.length - 1
        ? expected
        : FileSystemEntityType.directory;
    if (await FileSystemEntity.type(current, followLinks: false) != wanted) {
      throw const FormatException('Skill folder changed or contains links.');
    }
  }
  final stat = await FileStat.stat(path);
  final unixType = stat.mode & 0xf000;
  final allowedType = expected == FileSystemEntityType.directory
      ? 0x4000
      : 0x8000;
  if (stat.type != expected || (unixType != 0 && unixType != allowedType)) {
    throw const FormatException('Skill folders cannot contain special files.');
  }
  final resolved = await File(path).resolveSymbolicLinks();
  if (resolved != path) {
    throw const FormatException('Skill folder path changed or contains links.');
  }
  // Portable Dart cannot make these checks atomic with open (O_NOFOLLOW).
  // Bound the opened handle's reads too, including files that grow after stat.
}

Future<Uint8List> _readSkillFolderFile(
  File file, {
  required int remainingTotal,
}) async {
  final allowance = remainingTotal < 1048576 ? remainingTotal : 1048576;
  final opened = await file.open();
  try {
    if (await opened.length() > allowance) {
      throw const FormatException('Skill folder exceeds text limits.');
    }
    final builder = BytesBuilder(copy: false);
    var read = 0;
    while (true) {
      final remaining = allowance - read;
      // Read at most one sentinel byte beyond the remaining allowance; a file
      // growing after the handle's length preflight cannot trigger a full read.
      final chunkSize = remaining >= 65536 ? 65536 : remaining + 1;
      final chunk = await opened.read(chunkSize);
      if (chunk.isEmpty) break;
      if (chunk.length > remaining) {
        throw const FormatException('Skill folder exceeds text limits.');
      }
      read += chunk.length;
      builder.add(chunk);
    }
    return builder.takeBytes();
  } finally {
    await opened.close();
  }
}
