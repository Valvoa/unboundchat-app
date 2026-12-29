// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../place/place.dart' show placeText;

/// Wire names stay fixed; labels and icons belong to the presentation layer.
enum UiWeatherCondition {
  clear('clear'),
  partly('partly'),
  cloudy('cloudy'),
  rain('rain'),
  showers('showers'),
  storm('storm'),
  snow('snow'),
  fog('fog'),
  wind('wind'),
  nightClear('night-clear'),
  nightCloudy('night-cloudy');

  const UiWeatherCondition(this.code);
  final String code;
}

/// Current conditions from the named forecast source.
final class UiWeatherNow {
  const UiWeatherNow({
    required this.temp,
    required this.condition,
    this.wind,
    this.feels,
  });
  final double temp;
  final UiWeatherCondition condition;
  final String? wind;
  final double? feels;
}

/// One sourced hourly forecast and optional rain probability.
final class UiWeatherHour {
  const UiWeatherHour({
    required this.time,
    required this.temp,
    required this.condition,
    this.precip,
  });
  final String time;
  final double temp;
  final UiWeatherCondition condition;
  final double? precip;
}

/// One sourced daily forecast and optional rain probability.
final class UiWeatherDay {
  const UiWeatherDay({
    required this.day,
    required this.min,
    required this.max,
    required this.condition,
    this.precip,
  });
  final String day;
  final double min, max;
  final UiWeatherCondition condition;
  final double? precip;
}

/// Current conditions and bounded hourly and daily forecasts.
final class UiWeatherBlock extends UiBlock {
  UiWeatherBlock({
    super.title,
    required this.location,
    this.source,
    this.unit = 'C',
    required this.now,
    List<UiWeatherHour> hourly = const [],
    List<UiWeatherDay> daily = const [],
  }) : hourly = List.unmodifiable(hourly),
       daily = List.unmodifiable(daily);
  final String location, unit;
  final String? source;
  final UiWeatherNow now;
  final List<UiWeatherHour> hourly;
  final List<UiWeatherDay> daily;

  /// Fractions of the whole week's range. A constant week fills the track.
  ({double start, double width}) dayRange(UiWeatherDay day) {
    final low = daily.map((d) => d.min).reduce((a, b) => a < b ? a : b);
    final high = daily.map((d) => d.max).reduce((a, b) => a > b ? a : b);
    if (low == high) return (start: 0, width: 1);
    return (
      start: (day.min - low) / (high - low),
      width: (day.max - day.min) / (high - low),
    );
  }
}

UiWeatherCondition _condition(Map<String, dynamic> map) {
  final code = v.text(map, 'condition', truncate: false);
  for (final condition in UiWeatherCondition.values) {
    if (condition.code == code) return condition;
  }
  throw UiBlockInvalidReason.outOfRange;
}

double? _precip(Map<String, dynamic> map) {
  final value = v.optionalNumber(map, 'precip');
  if (value != null) v.inRange(value, 0, 100);
  return value;
}

UiWeatherBlock parseUiWeather(Map<String, dynamic> map) {
  final now = v.required(map, 'now');
  if (now is! Map<String, dynamic>) throw UiBlockInvalidReason.wrongType;
  final unit = map.containsKey('unit')
      ? v.text(map, 'unit', truncate: false)
      : 'C';
  if (!['C', 'F'].contains(unit)) throw UiBlockInvalidReason.outOfRange;
  return UiWeatherBlock(
    title: v.optionalText(map, 'title'),
    location: placeText(map, 'location'),
    source: v.optionalText(map, 'source'),
    unit: unit,
    now: UiWeatherNow(
      temp: v.number(v.required(now, 'temp')),
      condition: _condition(now),
      wind: v.optionalText(now, 'wind'),
      feels: v.optionalNumber(now, 'feels'),
    ),
    hourly:
        (map.containsKey('hourly')
                ? v.objects(map, 'hourly', 0, 24)
                : <Map<String, dynamic>>[])
            .map(
              (h) => UiWeatherHour(
                time: placeText(h, 'time'),
                temp: v.number(v.required(h, 'temp')),
                condition: _condition(h),
                precip: _precip(h),
              ),
            )
            .toList(),
    daily:
        (map.containsKey('daily')
                ? v.objects(map, 'daily', 0, 7)
                : <Map<String, dynamic>>[])
            .map((d) {
              final min = v.number(v.required(d, 'min'));
              final max = v.number(v.required(d, 'max'));
              v.inRange(min, null, max);
              return UiWeatherDay(
                day: placeText(d, 'day'),
                min: min,
                max: max,
                condition: _condition(d),
                precip: _precip(d),
              );
            })
            .toList(),
  );
}

String weatherNumber(double value) => value == value.roundToDouble()
    ? value.toInt().toString()
    : value.toString();

List<String> plainUiWeather(
  UiWeatherBlock block,
  UiPlainTextOptions options,
) => [
  block.location,
  if (block.source != null) block.source!,
  '${weatherNumber(block.now.temp)}°${block.unit} · ${block.now.condition.code}',
  if (block.now.wind != null) 'Wind: ${block.now.wind}',
  if (block.now.feels != null)
    'Feels like: ${weatherNumber(block.now.feels!)}°${block.unit}',
  for (final h in block.hourly)
    '${h.time} · ${weatherNumber(h.temp)}°${block.unit} · ${h.condition.code}${h.precip == null ? '' : ' · ${weatherNumber(h.precip!)}%'}',
  for (final d in block.daily)
    '${d.day} · ${weatherNumber(d.min)}–${weatherNumber(d.max)}°${block.unit} · ${d.condition.code}${d.precip == null ? '' : ' · ${weatherNumber(d.precip!)}%'}',
];

const uiBlockDefinition = UiBlockDefinition<UiWeatherBlock>(
  type: 'weather',
  parse: parseUiWeather,
  plainText: plainUiWeather,
);
