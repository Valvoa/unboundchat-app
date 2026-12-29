// SPDX-License-Identifier: MIT
import '../../../features/chat/domain/hermes_notification_preview.dart';
import '../../../l10n/app_localizations.dart';

/// Uses the same keys and translations as setHermesNotificationStrings.
Map<String, String> hermesDesktopStrings(AppLocalizations copy) => {
  'new_message': copy.hermesNotificationNewMessage,
  'needs_input': copy.agentRunNotificationNeedsInput,
  'media_image': copy.hermesNotificationMediaImage,
  'media_video': copy.hermesNotificationMediaVideo,
  'media_audio': copy.hermesNotificationMediaAudio,
  'media_voice': copy.hermesNotificationMediaVoice,
  'media_document': copy.hermesNotificationMediaDocument,
};

/// Port of HermesPreviewNotifier.replace. Desktop has no sender subtext slot.
({String title, String body}) hermesDesktopText(
  HermesNotificationPreview preview,
  Map<String, String> strings, {
  required bool showContent,
}) {
  // Android's generic title is the application label.
  const genericTitle = 'UnboundChat';
  final genericText =
      strings[preview.eventClass == 'needs_input'
          ? 'needs_input'
          : 'new_message']!;
  return (
    title: showContent
        ? sanitizeHermesDesktopText(preview.title, 80, genericTitle)
        : genericTitle,
    body: showContent
        ? sanitizeHermesDesktopText(
            preview.text ??
                strings['media_${preview.mediaKind}'] ??
                genericText,
            160,
            genericText,
          )
        : genericText,
  );
}

/// Code-point port of HermesPreviewPolicy.sanitize (including Java whitespace).
String sanitizeHermesDesktopText(String value, int cap, String fallback) {
  if (cap <= 0) throw ArgumentError.value(cap, 'cap');
  final clean = <int>[];
  var space = false;
  for (final code in value.runes) {
    if (_space(code)) {
      space = clean.isNotEmpty;
    } else if (code > 31 && !(code >= 127 && code <= 159) && !_format(code)) {
      if (space) clean.add(32);
      clean.add(code);
      space = false;
    }
  }
  if (clean.isEmpty) return fallback;
  return String.fromCharCodes(clean.take(cap)).trimRight();
}

bool _space(int c) =>
    (c >= 9 && c <= 13) ||
    (c >= 28 && c <= 32) ||
    c == 0x85 ||
    c == 0xa0 ||
    c == 0x1680 ||
    (c >= 0x2000 && c <= 0x200a) ||
    c == 0x2028 ||
    c == 0x2029 ||
    c == 0x202f ||
    c == 0x205f ||
    c == 0x3000;

// Unicode General_Category=Cf, the Character.FORMAT category used on Android.
bool _format(int c) =>
    c == 0xad ||
    (c >= 0x600 && c <= 0x605) ||
    c == 0x61c ||
    c == 0x6dd ||
    c == 0x70f ||
    (c >= 0x890 && c <= 0x891) ||
    c == 0x8e2 ||
    c == 0x180e ||
    (c >= 0x200b && c <= 0x200f) ||
    (c >= 0x202a && c <= 0x202e) ||
    (c >= 0x2060 && c <= 0x2064) ||
    (c >= 0x2066 && c <= 0x206f) ||
    c == 0xfeff ||
    (c >= 0xfff9 && c <= 0xfffb) ||
    c == 0x110bd ||
    c == 0x110cd ||
    (c >= 0x13430 && c <= 0x1343f) ||
    (c >= 0x1bca0 && c <= 0x1bca3) ||
    (c >= 0x1d173 && c <= 0x1d17a) ||
    c == 0xe0001 ||
    (c >= 0xe0020 && c <= 0xe007f);
