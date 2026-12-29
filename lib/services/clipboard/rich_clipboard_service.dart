// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:super_clipboard/super_clipboard.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

part 'recovery_clipboard_copy.dart';
part 'recovery_clipboard_platform.dart';

/// Service for copying content to clipboard with rich text (HTML) support.
///
/// Uses [super_clipboard] to write both HTML and plain text formats to the
/// clipboard, allowing rich text apps (Word, Google Docs, etc.) to paste
/// formatted content while plain text editors get the raw markdown.
class RichClipboardService {
  RichClipboardService({RecoveryClipboardOwnershipBackend? recoveryClipboard})
    : _recoveryClipboard = recoveryClipboard;
  final RecoveryClipboardOwnershipBackend? _recoveryClipboard;

  Future<RecoveryClipboardCopy?> copyRecoveryPhrase(String phrase) =>
      _RecoveryClipboardCopies.copy(phrase, _recoveryClipboard);

  /// Copy markdown content as rich text (HTML) to clipboard.
  ///
  /// Also includes plain text fallback for apps that don't support HTML.
  /// Returns true if copy succeeded, false otherwise.
  Future<bool> copyAsRichText(String markdownContent) async {
    try {
      final clipboard = SystemClipboard.instance;
      if (clipboard == null) {
        // Fallback to plain text if clipboard unavailable
        await _copyPlainTextFallback(markdownContent);
        return true;
      }

      // Convert markdown to HTML
      final html = _markdownToHtml(markdownContent);

      // Create clipboard item with both formats
      final item = DataWriterItem();
      item.add(Formats.htmlText(html));
      item.add(Formats.plainText(markdownContent));

      await clipboard.write([item]);
      return true;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiClipboardCopyFailed,
        fields: {'format': LogValue.token('rich_text')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      // Try plain text fallback
      try {
        await _copyPlainTextFallback(markdownContent);
        return true;
      } catch (fallbackError, fallbackStackTrace) {
        AppLogger.instance.event(
          LogEvents.uiClipboardCopyFailed,
          fields: {'format': LogValue.token('fallback_plain_text')},
          error: fallbackError,
          stackTrace: fallbackStackTrace,
        );
        // Plain-text fallback also failed; clipboard is unavailable.
        return false;
      }
    }
  }

  /// Copy plain text only (for user messages or when rich text isn't needed).
  Future<void> copyPlainText(String text) async {
    try {
      final clipboard = SystemClipboard.instance;
      if (clipboard == null) {
        await _copyPlainTextFallback(text);
        return;
      }

      final item = DataWriterItem();
      item.add(Formats.plainText(text));
      await clipboard.write([item]);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiClipboardCopyFailed,
        fields: {'format': LogValue.token('plain_text')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      await _copyPlainTextFallback(text);
    }
  }

  /// Convert Markdown to HTML with inline styling for rich text apps.
  ///
  /// Uses inline styles instead of a <style> block to prevent CSS rules
  /// from leaking as visible text when apps strip HTML tags but keep
  /// text nodes (e.g. messaging apps, some plain text fields).
  String _markdownToHtml(String markdown) {
    // Parse markdown with GitHub-flavored extensions (tables, strikethrough)
    final document = md.Document(
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: true,
    );

    final lines = markdown.split('\n');
    final nodes = document.parseLines(lines);
    var html = md.renderToHtml(nodes);

    // Apply inline styles via string replacement.
    // Order matters: handle <pre><code before <code to avoid double-styling.
    html = html
        .replaceAll(
          '<pre><code',
          '<pre style="background-color:#f4f4f4;padding:10px;'
              'border-radius:5px;overflow-x:auto"><code style='
              '"background-color:transparent;padding:0"',
        )
        .replaceAll(
          '<code>',
          '<code style="background-color:#f4f4f4;padding:2px 4px;'
              'border-radius:3px;font-family:monospace">',
        )
        .replaceAll(
          '<pre>',
          '<pre style="background-color:#f4f4f4;padding:10px;'
              'border-radius:5px;overflow-x:auto">',
        )
        .replaceAll(
          '<blockquote>',
          '<blockquote style="border-left:3px solid #ccc;'
              'margin-left:0;padding-left:10px;color:#666">',
        )
        .replaceAll('<table>', '<table style="border-collapse:collapse">')
        .replaceAll(
          '<th>',
          '<th style="border:1px solid #ddd;padding:8px;'
              'text-align:left;background-color:#f4f4f4">',
        )
        .replaceAll(
          '<td>',
          '<td style="border:1px solid #ddd;padding:8px;'
              'text-align:left">',
        );

    // Wrap in minimal HTML document — no <style> block
    return '<!DOCTYPE html><html><head>'
        '<meta charset="utf-8"></head>'
        '<body style="font-family:-apple-system,BlinkMacSystemFont,'
        "'Segoe UI',Roboto,sans-serif"
        '">$html</body></html>';
  }

  /// Fallback to Flutter's basic clipboard API.
  Future<void> _copyPlainTextFallback(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
  }
}

/// Provider for [RichClipboardService].
final richClipboardServiceProvider = Provider<RichClipboardService>((ref) {
  return RichClipboardService();
});
