// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../place/place.dart';
import 'dayplan_time.dart';

/// One day of timed stops and journeys between them.
final class UiDayplanBlock extends UiBlock {
  UiDayplanBlock({
    super.title,
    this.duration,
    this.date,
    required List<UiDayplanItem> items,
    required List<UiTravelLeg?> legs,
  }) : items = List.unmodifiable(items),
       legs = List.unmodifiable(legs);
  final String? duration;
  final DateTime? date;
  final List<UiDayplanItem> items;
  final List<UiTravelLeg?> legs;
}

/// A timed stop with optional cost and map destination.
final class UiDayplanItem {
  const UiDayplanItem({
    required this.time,
    required this.title,
    this.detail,
    this.place,
    this.cost,
  });
  final String time, title;
  final String? detail, cost;
  final UiPlace? place;
}

enum UiTravelMode { walk, car, bus, train, boat, bike }

/// A journey after a stop, with its supplied duration.
final class UiTravelLeg {
  const UiTravelLeg({required this.mode, required this.duration, this.note});
  final UiTravelMode mode;
  final String duration;
  final String? note;
}

UiDayplanBlock parseUiDayplan(Map<String, dynamic> map) {
  final items = v.objects(map, 'items', 1, 15).map((item) {
    final place = item['place'];
    if (item.containsKey('place') && place is! Map<String, dynamic>) {
      throw UiBlockInvalidReason.wrongType;
    }
    return UiDayplanItem(
      time: placeText(item, 'time'),
      title: placeText(item, 'title'),
      detail: v.optionalText(item, 'detail', cap: 400),
      cost: v.optionalText(item, 'cost'),
      place: place == null ? null : parsePlace(place as Map<String, dynamic>),
    );
  }).toList();
  final legs = map.containsKey('legs')
      ? v.list(map, 'legs', 0, items.length - 1).map((leg) {
          if (leg == null) return null;
          if (leg is! Map<String, dynamic>) {
            throw UiBlockInvalidReason.wrongType;
          }
          return UiTravelLeg(
            mode: v.enumValue(leg, 'mode', UiTravelMode.values),
            duration: placeText(leg, 'duration'),
            note: v.optionalText(leg, 'note'),
          );
        }).toList()
      : <UiTravelLeg?>[];
  return UiDayplanBlock(
    title: v.optionalText(map, 'title'),
    duration: v.optionalText(map, 'duration'),
    date: uiLocalDate(map['date']),
    items: items,
    legs: legs,
  );
}

List<String> plainUiDayplan(
  UiDayplanBlock block,
  UiPlainTextOptions options,
) => [
  if (block.duration != null) block.duration!,
  for (var i = 0; i < block.items.length; i++) ...[
    '${block.items[i].time} · ${block.items[i].title}',
    if (block.items[i].detail != null) block.items[i].detail!,
    if (block.items[i].cost != null) block.items[i].cost!,
    if (block.items[i].place != null) ...placePlainText(block.items[i].place!),
    if (i < block.legs.length && block.legs[i] != null)
      '${block.legs[i]!.mode.name} · ${block.legs[i]!.duration}${block.legs[i]!.note == null ? '' : ' · ${block.legs[i]!.note}'}',
  ],
];

const uiBlockDefinition = UiBlockDefinition<UiDayplanBlock>(
  type: 'dayplan',
  parse: parseUiDayplan,
  plainText: plainUiDayplan,
);
