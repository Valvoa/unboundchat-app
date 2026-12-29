// SPDX-License-Identifier: MIT
/// In-band manual icon ownership in the existing synced `emoji` column.
///
/// Automatic values keep the shipped `phosphor:<name>@<hue>` format (or a
/// legacy emoji). Manual values append `;manual;automatic=<last AI value>`.
/// Sync treats the column as opaque text and backups copy the database, so
/// the ownership and fallback travel with the glyph without a schema change.
/// Only updated clients honor ownership; older clients can still replace it.
abstract final class ConversationIconChoice {
  static const _marker = ';manual;automatic=';

  static bool isManual(String? raw) =>
      raw != null && raw.startsWith('phosphor:') && raw.contains(_marker);

  /// The glyph and hue, with ownership metadata removed for rendering.
  static String? displayIcon(String? raw) =>
      isManual(raw) ? raw!.substring(0, raw.indexOf(_marker)) : raw;

  /// The last AI choice, restored when the user selects Automatic.
  static String? automaticIcon(String? raw) {
    if (!isManual(raw)) return raw;
    final value = raw!.substring(raw.indexOf(_marker) + _marker.length);
    return value.isEmpty ? null : value;
  }

  /// Keep the original AI fallback through repeated manual selections.
  static String chooseManual(String icon, String? current) {
    if (!icon.startsWith('phosphor:') || icon.contains(_marker)) {
      throw ArgumentError.value(icon, 'icon', 'Expected an automatic icon');
    }
    return '$icon$_marker${automaticIcon(current) ?? ''}';
  }

  /// A late AI result may update the fallback, but never the manual glyph.
  static String? applyAutomatic(String? current, String? generated) =>
      isManual(current)
      ? '${displayIcon(current)}$_marker${generated ?? automaticIcon(current) ?? ''}'
      : generated;
}
