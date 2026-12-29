// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A sourced market quote. The source timestamp is preserved with its offset.
final class UiTickerBlock extends UiBlock {
  UiTickerBlock({
    super.title,
    required this.symbol,
    required this.name,
    required this.price,
    required this.currency,
    required this.asOf,
    this.change,
    this.changePct,
    this.range,
    this.source,
    List<double> series = const [],
    List<UiTickerStat> stats = const [],
  }) : series = List.unmodifiable(series),
       stats = List.unmodifiable(stats);
  final String symbol, name, currency, asOf;
  final double price;
  final double? change, changePct;
  final String? range, source;
  final List<double> series;
  final List<UiTickerStat> stats;

  /// Missing changes stay absent; neither price nor series imply a change.
  bool get hasChange => change != null || changePct != null;
  bool get isDown => (change ?? changePct ?? 0) < 0;
  String get changeText => [
    isDown ? '▼' : '▲',
    if (change != null) tickerSigned(change!),
    if (changePct != null) '(${tickerSigned(changePct!)} %)',
  ].join(' ');
}

/// One fact provided alongside a quote, never computed market information.
final class UiTickerStat {
  const UiTickerStat(this.label, this.value);
  final String label, value;
}

String _text(Map<String, dynamic> map, String key, int cap) {
  final value = v.text(map, key, truncate: false);
  if (value.isEmpty || value.runes.length > cap) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

String? _optionalText(Map<String, dynamic> map, String key, int cap) =>
    map.containsKey(key) ? _text(map, key, cap) : null;

String _asOf(Map<String, dynamic> map) {
  final value = _text(map, 'asOf', 80);
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,6})?)?(Z|[+-]\d{2}:\d{2})$',
  ).firstMatch(value);
  if (match == null) throw UiBlockInvalidReason.outOfRange;
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  final date = DateTime.utc(year, month, day);
  final offset = match[7]!;
  if (date.year != year ||
      date.month != month ||
      date.day != day ||
      int.parse(match[4]!) > 23 ||
      int.parse(match[5]!) > 59 ||
      int.parse(match[6] ?? '0') > 59 ||
      (offset != 'Z' &&
          (int.parse(offset.substring(1, 3)) > 23 ||
              int.parse(offset.substring(4)) > 59))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

/// Rejects over-limit payloads; it never trims away sourced information.
UiTickerBlock parseUiTicker(Map<String, dynamic> map) {
  final range = _optionalText(map, 'range', 3);
  if (range != null &&
      !['1D', '5D', '1M', '6M', '1Y', '5Y', 'MAX'].contains(range)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiTickerBlock(
    title: v.optionalText(map, 'title'),
    symbol: _text(map, 'symbol', 16),
    name: _text(map, 'name', 80),
    price: v.number(v.required(map, 'price')),
    currency: _text(map, 'currency', 8),
    asOf: _asOf(map),
    change: v.optionalNumber(map, 'change'),
    changePct: v.optionalNumber(map, 'changePct'),
    range: range,
    source: _optionalText(map, 'source', 60),
    series: map.containsKey('series')
        ? v.list(map, 'series', 0, 240).map(v.number).toList()
        : const [],
    stats: [
      if (map.containsKey('stats'))
        for (final stat in v.objects(map, 'stats', 0, 8))
          UiTickerStat(_text(stat, 'label', 80), _text(stat, 'value', 120)),
    ],
  );
}

/// Keep small FX prices and changes intact while showing at least two decimals.
String tickerNumber(double value) {
  if (value == 0) return '0.00';
  final text = uiPlainNumber(value);
  if (text.contains('e')) return text;
  if (!text.contains('.')) return '$text.00';
  return text.length - text.indexOf('.') == 2 ? '${text}0' : text;
}

String tickerSigned(double value) =>
    '${value >= 0 ? '+' : ''}${uiPlainNumber(value == 0 ? 0 : value)}';

List<String> plainUiTicker(UiTickerBlock block, UiPlainTextOptions options) => [
  '${block.symbol} ${tickerNumber(block.price)} ${block.currency}'
      '${block.hasChange ? ' ${block.changeText}' : ''} as of ${block.asOf}',
  block.name,
  if (block.range != null) block.range!,
  for (final stat in block.stats) '${stat.label}: ${stat.value}',
  if (block.source != null) block.source!,
];

const uiBlockDefinition = UiBlockDefinition<UiTickerBlock>(
  type: 'ticker',
  parse: parseUiTicker,
  plainText: plainUiTicker,
);
