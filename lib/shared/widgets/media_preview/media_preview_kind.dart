// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

/// What an in-app preview can show for one stored file.
///
/// [none] is the answer for everything the app has no body for — including a
/// file that is simply too big to open without a stutter — and every caller
/// treats it as "keep the old hand-off to another app".
enum MediaPreviewKind {
  text,
  markdown,
  code,
  json,
  csv,
  pdf,
  archive,
  video,
  none,
}

/// Largest text-like file that is decoded and laid out in the app.
///
/// The body builds lazily by line, so the cost that actually bounds this is
/// the UTF-8 decode plus the line split, both of which run on the UI isolate.
const int mediaPreviewTextMaximumBytes = 2 * 1024 * 1024;

/// Largest PDF that is handed to the rasteriser.
const int mediaPreviewPdfMaximumBytes = 32 * 1024 * 1024;

/// Largest archive whose central directory is parsed.
///
/// Nothing is inflated, so this bounds the header walk rather than any
/// decompressed payload.
const int mediaPreviewArchiveMaximumBytes = 64 * 1024 * 1024;

/// Whether [platform] has a `video_player` implementation.
///
/// Windows and Linux have none, and Flutter widget tests run on Linux, so this
/// is injected rather than read from `defaultTargetPlatform` inside the
/// classifier: a table test has to be able to ask for every answer.
bool mediaPreviewVideoSupportedOn(TargetPlatform platform) =>
    switch (platform) {
      TargetPlatform.android ||
      TargetPlatform.iOS ||
      TargetPlatform.macOS => true,
      TargetPlatform.windows ||
      TargetPlatform.linux ||
      TargetPlatform.fuchsia => false,
    };

/// The running platform's video answer, for call sites with nothing to inject.
bool defaultMediaPreviewVideoSupport() =>
    !kIsWeb && mediaPreviewVideoSupportedOn(defaultTargetPlatform);

/// Which in-app preview, if any, [mimeType]/[fileName] of [sizeBytes] gets.
///
/// Pure and total: no I/O, no context, no platform read of its own. A declared
/// [mimeType] wins whenever it says something specific, because a sender can
/// name a PDF `report` or `report.bin`; a generic type
/// (`application/octet-stream` and friends) falls back to the extension.
///
/// An unknown [sizeBytes] is treated as "over the cap" for every kind that has
/// one: a file whose size the vault could not record is exactly the file whose
/// decode must not be attempted blind.
MediaPreviewKind previewKindFor({
  String? mimeType,
  String? fileName,
  int? sizeBytes,
  bool Function() videoSupported = defaultMediaPreviewVideoSupport,
}) {
  final kind =
      _kindForMimeType(mimeType) ?? _kindForExtension(fileName) ?? _none;
  return _withinCap(kind, sizeBytes, videoSupported);
}

const MediaPreviewKind _none = MediaPreviewKind.none;

MediaPreviewKind _withinCap(
  MediaPreviewKind kind,
  int? sizeBytes,
  bool Function() videoSupported,
) {
  final cap = switch (kind) {
    MediaPreviewKind.text ||
    MediaPreviewKind.markdown ||
    MediaPreviewKind.code ||
    MediaPreviewKind.json ||
    MediaPreviewKind.csv => mediaPreviewTextMaximumBytes,
    MediaPreviewKind.pdf => mediaPreviewPdfMaximumBytes,
    MediaPreviewKind.archive => mediaPreviewArchiveMaximumBytes,
    MediaPreviewKind.video || MediaPreviewKind.none => null,
  };
  if (cap != null && (sizeBytes == null || sizeBytes > cap)) return _none;
  if (kind == MediaPreviewKind.video && !videoSupported()) return _none;
  return kind;
}

/// Types that carry no information about the content, so the name decides.
const _genericMimeTypes = <String>{
  'application/octet-stream',
  'binary/octet-stream',
  'application/unknown',
  'application/x-binary',
};

MediaPreviewKind? _kindForMimeType(String? mimeType) {
  if (mimeType == null) return null;
  final type = mimeType.trim().toLowerCase().split(';').first.trim();
  if (type.isEmpty || _genericMimeTypes.contains(type)) return null;
  if (_zipMimeTypes.contains(type)) return MediaPreviewKind.archive;
  if (_codeMimeTypes.contains(type)) return MediaPreviewKind.code;
  return switch (type) {
    'application/pdf' => MediaPreviewKind.pdf,
    'application/json' || 'text/json' => MediaPreviewKind.json,
    'text/markdown' || 'text/x-markdown' => MediaPreviewKind.markdown,
    'text/csv' || 'text/tab-separated-values' => MediaPreviewKind.csv,
    'text/plain' => MediaPreviewKind.text,
    _ when type.startsWith('video/') => MediaPreviewKind.video,
    // Anything else textual is source-ish: HTML, XML, CSS, shell.
    _ when type.startsWith('text/') => MediaPreviewKind.code,
    _ => null,
  };
}

MediaPreviewKind? _kindForExtension(String? fileName) {
  if (fileName == null) return null;
  final dot = fileName.lastIndexOf('.');
  if (dot <= 0 || dot == fileName.length - 1) return null;
  final extension = fileName.substring(dot + 1).toLowerCase();
  if (_codeExtensions.contains(extension)) return MediaPreviewKind.code;
  if (_videoExtensions.contains(extension)) return MediaPreviewKind.video;
  return switch (extension) {
    'pdf' => MediaPreviewKind.pdf,
    'zip' => MediaPreviewKind.archive,
    'md' || 'markdown' => MediaPreviewKind.markdown,
    'json' => MediaPreviewKind.json,
    'csv' || 'tsv' => MediaPreviewKind.csv,
    'txt' || 'text' || 'log' => MediaPreviewKind.text,
    _ => null,
  };
}

/// Only zip is listed: every other container would have to be decompressed
/// before its members could even be named.
const _zipMimeTypes = <String>{
  'application/zip',
  'application/x-zip-compressed',
};

const _codeMimeTypes = <String>{
  'application/javascript',
  'application/x-javascript',
  'application/x-sh',
  'application/xml',
  'application/xhtml+xml',
  'application/x-yaml',
  'application/yaml',
  'application/toml',
};

const _codeExtensions = <String>{
  'dart',
  'js',
  'mjs',
  'cjs',
  'ts',
  'tsx',
  'jsx',
  'py',
  'java',
  'kt',
  'kts',
  'swift',
  'c',
  'h',
  'cpp',
  'cc',
  'hpp',
  'cs',
  'go',
  'rs',
  'rb',
  'php',
  'sh',
  'bash',
  'zsh',
  'ps1',
  'html',
  'htm',
  'css',
  'scss',
  'xml',
  'yaml',
  'yml',
  'toml',
  'ini',
  'cfg',
  'conf',
  'sql',
  'gradle',
  'properties',
};

const _videoExtensions = <String>{
  'mp4',
  'm4v',
  'mov',
  'mkv',
  'webm',
  'avi',
  '3gp',
};
