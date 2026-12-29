// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/utils/markdown_normalizer.dart';

/// Lets a shared Markdown renderer keep the owning message's role.
class MarkerEmojiScope extends InheritedWidget {
  const MarkerEmojiScope({
    super.key,
    required this.enabled,
    required super.child,
  });
  final bool enabled;

  static bool allows(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MarkerEmojiScope>()?.enabled ??
      true;

  @override
  bool updateShouldNotify(MarkerEmojiScope oldWidget) =>
      enabled != oldWidget.enabled;
}

/// A source range eligible for a render-only marker chip.
typedef MarkerEmojiMatch = ({int start, int end, String emoji});

enum MarkerEmojiTone { danger, warning, success, accent }

typedef _Marker = ({List<String> glyphs, IconData icon, MarkerEmojiTone tone});

// Aliases share one meaning. Keep the catalogue small and intentional.
const _markers = <_Marker>[
  (
    glyphs: ['👉', '➡'],
    icon: LucideIcons.arrowRight,
    tone: MarkerEmojiTone.accent,
  ),
  (glyphs: ['🚨'], icon: LucideIcons.siren, tone: MarkerEmojiTone.danger),
  (
    glyphs: ['❗', '‼'],
    icon: LucideIcons.alertCircle,
    tone: MarkerEmojiTone.danger,
  ),
  (glyphs: ['⛔'], icon: LucideIcons.ban, tone: MarkerEmojiTone.danger),
  (glyphs: ['🛑'], icon: LucideIcons.xOctagon, tone: MarkerEmojiTone.danger),
  (
    glyphs: ['⚠'],
    icon: LucideIcons.alertTriangle,
    tone: MarkerEmojiTone.warning,
  ),
  (glyphs: ['💡'], icon: LucideIcons.lightbulb, tone: MarkerEmojiTone.warning),
  (glyphs: ['⏰'], icon: LucideIcons.alarmClock, tone: MarkerEmojiTone.warning),
  (
    glyphs: ['✅', '✔'],
    icon: LucideIcons.checkCircle2,
    tone: MarkerEmojiTone.success,
  ),
  (glyphs: ['🟢'], icon: LucideIcons.circle, tone: MarkerEmojiTone.success),
  (glyphs: ['❌'], icon: LucideIcons.xCircle, tone: MarkerEmojiTone.danger),
  (glyphs: ['ℹ'], icon: LucideIcons.info, tone: MarkerEmojiTone.accent),
  (glyphs: ['📌'], icon: LucideIcons.pin, tone: MarkerEmojiTone.accent),
  (glyphs: ['📍'], icon: LucideIcons.mapPin, tone: MarkerEmojiTone.accent),
  (
    glyphs: ['📅', '🗓'],
    icon: LucideIcons.calendar,
    tone: MarkerEmojiTone.accent,
  ),
  (glyphs: ['🕒', '⏱'], icon: LucideIcons.clock, tone: MarkerEmojiTone.accent),
  (glyphs: ['📰'], icon: LucideIcons.newspaper, tone: MarkerEmojiTone.accent),
  (glyphs: ['🔗'], icon: LucideIcons.link, tone: MarkerEmojiTone.accent),
  (glyphs: ['📞'], icon: LucideIcons.phone, tone: MarkerEmojiTone.accent),
  (glyphs: ['✉', '📧'], icon: LucideIcons.mail, tone: MarkerEmojiTone.accent),
  (
    glyphs: ['💰', '💶', '💵'],
    icon: LucideIcons.banknote,
    tone: MarkerEmojiTone.accent,
  ),
  (glyphs: ['📈'], icon: LucideIcons.trendingUp, tone: MarkerEmojiTone.success),
  (
    glyphs: ['📉'],
    icon: LucideIcons.trendingDown,
    tone: MarkerEmojiTone.danger,
  ),
  (glyphs: ['🔥'], icon: LucideIcons.flame, tone: MarkerEmojiTone.warning),
  (glyphs: ['⭐'], icon: LucideIcons.star, tone: MarkerEmojiTone.accent),
  (glyphs: ['🎯'], icon: LucideIcons.target, tone: MarkerEmojiTone.accent),
  (glyphs: ['🧭'], icon: LucideIcons.compass, tone: MarkerEmojiTone.accent),
  (glyphs: ['✈'], icon: LucideIcons.plane, tone: MarkerEmojiTone.accent),
  (glyphs: ['🚗'], icon: LucideIcons.car, tone: MarkerEmojiTone.accent),
  (glyphs: ['🏨'], icon: LucideIcons.bedDouble, tone: MarkerEmojiTone.accent),
  (glyphs: ['🍽'], icon: LucideIcons.utensils, tone: MarkerEmojiTone.accent),
  (
    glyphs: ['🌦'],
    icon: LucideIcons.cloudSunRain,
    tone: MarkerEmojiTone.accent,
  ),
  (glyphs: ['☀'], icon: LucideIcons.sun, tone: MarkerEmojiTone.accent),
  (glyphs: ['🌧'], icon: LucideIcons.cloudRain, tone: MarkerEmojiTone.accent),
  (glyphs: ['📝'], icon: LucideIcons.fileEdit, tone: MarkerEmojiTone.accent),
  (glyphs: ['🔒'], icon: LucideIcons.lock, tone: MarkerEmojiTone.accent),
  (glyphs: ['🔔'], icon: LucideIcons.bell, tone: MarkerEmojiTone.accent),
];

final _byGlyph = {
  for (final marker in _markers)
    for (final glyph in marker.glyphs) glyph: marker,
};
String _baseGlyph(String glyph) {
  final base = glyph.replaceAll('\uFE0F', '');
  // Only the approved pointing-hand alias accepts a skin-tone modifier.
  if (base.runes.length == 2 &&
      base.runes.first == 0x1f449 &&
      base.runes.last >= 0x1f3fb &&
      base.runes.last <= 0x1f3ff) {
    return '👉';
  }
  return base;
}

final _boundary = RegExp(
  r'(^[ \t]*(?:#{1,6} |[-*+] |\d+[.)] |>[ \t]*|\|[ \t]*)?| · |\|[ \t]*)',
  multiLine: true,
);

/// Finds whole emoji graphemes at prose boundaries, never inside code.
List<MarkerEmojiMatch> markerEmojiMatches(String text, {bool enabled = true}) {
  if (!enabled) return const [];
  final code = findMarkdownCodeRanges(text);
  final result = <MarkerEmojiMatch>[];
  for (final boundary in _boundary.allMatches(text)) {
    if (boundary[0]!.contains('|')) {
      final lineStart = boundary.start == 0
          ? 0
          : text.lastIndexOf('\n', boundary.start - 1) + 1;
      final lineEnd = text.indexOf('\n', lineStart);
      final line = text.substring(
        lineStart,
        lineEnd < 0 ? text.length : lineEnd,
      );
      if (!line.trimLeft().startsWith('|')) continue;
    }
    var start = boundary.end;
    // A marker may be the first part of an emphasized label.
    while (start < text.length && '*_'.contains(text[start])) {
      start++;
    }
    if (code.any((range) => range.contains(start))) continue;
    if (start >= text.length) continue;
    final grapheme = CharacterRange.at(text, start)..moveNext();
    final glyph = grapheme.current;
    final base = _baseGlyph(glyph);
    if (_byGlyph.containsKey(base)) {
      result.add((start: start, end: start + glyph.length, emoji: glyph));
    }
  }
  if (result.isNotEmpty) {
    AppLogger.instance.event(
      LogEvents.chatMarkerMappingObserved,
      fields: {
        'mappedCount': LogValue.count(result.length),
        'phase': LogValue.token('supported'),
      },
    );
  }
  return result;
}

/// Replaces only the drawn glyph. Its zero-width text still supplies native
/// selection and speech; the decorative placeholder is excluded from both.
TextSpan markerEmojiSpan(BuildContext context, String emoji, TextStyle style) {
  final marker = _byGlyph[_baseGlyph(emoji)]!;
  final fontSize = style.fontSize ?? AppTypography.chatBody.fontSize!;
  // WidgetSpan applies the paragraph's text scale to its child once.
  final line = fontSize * (style.height ?? 1.2);
  final tile = AppSpacing.xl.clamp(0.0, line);
  return TextSpan(
    children: [
      TextSpan(
        text: emoji,
        style: const TextStyle(fontSize: 0, height: 0, letterSpacing: 0),
      ),
      WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: SelectionContainer.disabled(
          child: ExcludeSemantics(
            child: MarkerEmojiChip(
              emoji: emoji,
              tone: marker.tone,
              icon: marker.icon,
              size: tile,
            ),
          ),
        ),
      ),
    ],
  );
}

/// Open Rail's compact semantic tile, scaled within the existing text line.
class MarkerEmojiChip extends StatelessWidget {
  const MarkerEmojiChip({
    super.key,
    required this.emoji,
    required this.tone,
    required this.icon,
    required this.size,
  });
  final String emoji;
  final MarkerEmojiTone tone;
  final IconData icon;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final (ink, background) = switch (tone) {
      MarkerEmojiTone.danger => (c.danger, c.dangerContainer),
      MarkerEmojiTone.warning => (c.warning, c.warningContainer),
      MarkerEmojiTone.success => (c.success, c.successContainer),
      MarkerEmojiTone.accent => (c.accentInk, c.accentContainer),
    };
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: background, borderRadius: AppRadius.rS),
      child: Icon(icon, size: size * AppSpacing.l / AppSpacing.xl, color: ink),
    );
  }
}
