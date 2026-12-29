// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:path/path.dart' as p;

import '../errors/exceptions.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Portable names for new attachment writes; stored row paths stay authoritative.
abstract final class AttachmentStoragePath {
  /// Leaves room for temporary suffixes within common 255-byte component limits.
  static const maxNameBytes = 200;

  static final _invalid = RegExp(r'[\x00-\x1f\x7f-\x9f<>:"/\\|?*]');
  static final _trailing = RegExp(r'[. ]+$');
  static final _reserved = RegExp(
    r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³])$',
    caseSensitive: false,
  );

  /// Keeps the last segment and its extension, falling back to [attachmentId].
  /// Both separator styles are handled regardless of the current platform.
  static String safeFileName(String name, {required String attachmentId}) =>
      _safeName(name, _safeName(attachmentId, 'attachment', 80), maxNameBytes);

  /// Builds a bounded new filename with an id prefix for legacy discovery.
  static String forAttachment(
    String directory, {
    required String attachmentId,
    required String fileName,
  }) {
    final id = _safeName(attachmentId, 'attachment', 80);
    final name = _safeName(
      fileName,
      id,
      maxNameBytes - utf8.encode(id).length - 1,
    );
    return withinDirectory(directory, '$id-$name');
  }

  /// Canonicalizes a joined path and refuses the root itself or any escape.
  /// This is a path check; callers own the directory and its link policy.
  static String withinDirectory(
    String directory,
    String relativePath, {
    p.Context? context,
  }) {
    final paths = context ?? p.context;
    final root = paths.normalize(paths.absolute(directory));
    final target = paths.normalize(paths.join(root, relativePath));
    if (!paths.isWithin(paths.canonicalize(root), paths.canonicalize(target))) {
      AppLogger.instance.event(
        LogEvents.storageAttachmentPathBlocked,
        fields: {
          'errorCode': LogValue.errorCode(AppErrorCode.attachmentPathInvalid),
        },
      );
      throw const AttachmentPathException();
    }
    // Windows canonicalization folds case. Use it for the check only so the
    // stored spelling, including Unicode capitals, survives a new write.
    return target;
  }

  static String _safeName(String source, String fallback, int limit) {
    // Splitting rather than host basename also treats a trailing separator as
    // an empty name, never as permission to use its parent directory's name.
    final segment = source.replaceAll('\\', '/').split('/').last;
    var name = segment.replaceAll(_invalid, '');
    final trimmed = name.replaceAll(_trailing, '');
    final stem = trimmed.split('.').first.replaceAll(_trailing, '');
    if (trimmed.isEmpty || name != trimmed || _reserved.hasMatch(stem)) {
      final extension = p.posix.extension(trimmed);
      name = '$fallback$extension';
    }
    final extension = _truncate(p.posix.extension(name), limit ~/ 2);
    final stemPart = p.posix.basenameWithoutExtension(name);
    final result =
        '${_truncate(stemPart, limit - utf8.encode(extension).length)}'
        '$extension';
    return result.replaceAll(_trailing, '');
  }

  static String _truncate(String value, int bytes) {
    final result = StringBuffer();
    var used = 0;
    for (final rune in value.runes) {
      final character = String.fromCharCode(rune);
      used += utf8.encode(character).length;
      if (used > bytes) break;
      result.write(character);
    }
    return result.toString();
  }
}

/// A new attachment path was refused without exposing its private name.
final class AttachmentPathException with LoggableError implements Exception {
  /// Creates a content-free containment failure.
  const AttachmentPathException();

  @override
  String get errorCode => AppErrorCode.attachmentPathInvalid;

  @override
  String toString() => 'AttachmentPathException($errorCode)';
}
