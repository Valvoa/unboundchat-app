// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../booking/travel_fields.dart';

/// One airport endpoint, retaining the source offset and local clock.
final class UiFlightAirport {
  const UiFlightAirport({
    required this.code,
    this.city,
    this.terminal,
    this.gate,
    this.scheduled,
    this.actual,
  });
  final String code;
  final String? city, terminal, gate, scheduled, actual;
}

enum UiFlightStatus {
  scheduled,
  boarding,
  departed,
  delayed,
  cancelled,
  landed,
  diverted,
}

/// One sourced flight leg, retaining both airport clocks.
final class UiFlightBlock extends UiBlock {
  const UiFlightBlock({
    required this.from,
    required this.to,
    this.airline,
    this.number,
    this.date,
    this.status = UiFlightStatus.scheduled,
    this.duration,
    this.seat,
    this.baggage,
    this.aircraft,
  });
  final UiFlightAirport from, to;
  final String? airline, number, date, duration, seat, baggage, aircraft;
  final UiFlightStatus status;
}

UiFlightAirport _airport(Map<String, dynamic> map, String key) {
  final value = v.required(map, key);
  if (value is! Map<String, dynamic>) throw UiBlockInvalidReason.wrongType;
  final code = travelText(value, 'code', 3);
  if (!RegExp(r'^[A-Z]{3}$').hasMatch(code)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final scheduled = value.containsKey('scheduled')
      ? travelDate(value, 'scheduled')
      : null;
  final actual = value.containsKey('actual')
      ? travelDate(value, 'actual')
      : null;
  return UiFlightAirport(
    code: code,
    city: travelOptional(value, 'city', 80),
    terminal: travelOptional(value, 'terminal', 20),
    gate: travelOptional(value, 'gate', 20),
    scheduled: scheduled,
    actual: actual,
  );
}

UiFlightBlock parseUiFlight(Map<String, dynamic> map) => UiFlightBlock(
  from: _airport(map, 'from'),
  to: _airport(map, 'to'),
  airline: travelOptional(map, 'airline', 60),
  number: travelOptional(map, 'number', 10),
  date: map.containsKey('date')
      ? travelDate(map, 'date', dateOnly: true)
      : null,
  status: map.containsKey('status')
      ? v.enumValue(map, 'status', UiFlightStatus.values)
      : UiFlightStatus.scheduled,
  duration: travelOptional(map, 'duration', 40),
  seat: travelOptional(map, 'seat', 20),
  baggage: travelOptional(map, 'baggage', 40),
  aircraft: travelOptional(map, 'aircraft', 80),
);

List<String> plainUiFlight(UiFlightBlock block, UiPlainTextOptions options) => [
  [
    if (block.airline != null) block.airline!,
    if (block.number != null) block.number!,
  ].join(' · '),
  if (block.date != null) block.date!,
  '${block.from.code} → ${block.to.code}',
  block.status.name,
  for (final airport in [block.from, block.to]) ...[
    [airport.code, if (airport.city != null) airport.city!].join(' · '),
    if (airport.scheduled != null) 'Scheduled: ${airport.scheduled}',
    if (airport.actual != null) 'Actual: ${airport.actual}',
    if (airport.terminal != null) 'Terminal: ${airport.terminal}',
    if (airport.gate != null) 'Gate: ${airport.gate}',
  ],
  if (block.duration != null) block.duration!,
  if (block.seat != null) 'Seat: ${block.seat}',
  if (block.baggage != null) 'Baggage belt: ${block.baggage}',
  if (block.aircraft != null) block.aircraft!,
];

const uiBlockDefinition = UiBlockDefinition<UiFlightBlock>(
  type: 'flight',
  parse: parseUiFlight,
  plainText: plainUiFlight,
);
