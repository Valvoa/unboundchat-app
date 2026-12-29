// SPDX-License-Identifier: MIT
/// Platform-independent grammar for the attachment keys published by clients.
abstract final class AttachmentBlobPath {
  /// Persisted with path-invalid holds, independently of the app version.
  static const validatorVersion = 1;

  static final _unsafe = RegExp(r'[\x00-\x20\x7f\\%?#]');
  static final _uploadId = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );
  static final _generation = RegExp(r'^(0|[1-9][0-9]*)$');
  static final _legacyAttachmentId = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// Returns the declared cipher format, or null for an unsafe/unknown key.
  /// Legacy Supabase keys and generation-owned S3 keys have the same suffix.
  static int? cipherFormat(String key, {required String owner}) {
    if (key.length > 1024 || _unsafe.hasMatch(key)) return null;
    final parts = key.split('/');
    if (parts.length < 3 ||
        parts.first != owner ||
        parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
      return null;
    }
    var offset = 1;
    if (parts[1] == '.sync-generation') {
      if (parts.length < 6 ||
          !_generation.hasMatch(parts[2]) ||
          parts[2].length > 19 ||
          (parts[2].length == 19 &&
              parts[2].compareTo('9223372036854775807') > 0) ||
          !_uploadId.hasMatch(parts[3])) {
        return null;
      }
      offset = 4;
    }
    final suffix = parts.sublist(offset);
    if (suffix.contains('.sync-generation')) return null;
    // Clients before 2026-01-24 published `OWNER/ID/<sanitized original
    // name>` with the same v1 ciphertext that `OWNER/ID/file.bin` carries.
    // Generation keys came later, so only a plain owner key can have it.
    if (offset == 1 &&
        suffix.length == 2 &&
        suffix.last != 'file.bin' &&
        _legacyAttachmentId.hasMatch(suffix.first)) {
      return 1;
    }
    if (suffix.last != 'file.bin') return null;
    return switch (suffix) {
      [_, 'file.bin'] => 1,
      [_, 'v2', 'file.bin'] => 2,
      [_, 'v3', 'file.bin'] => 3,
      _ => null,
    };
  }
}
