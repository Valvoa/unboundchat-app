// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import 'travel_fields.dart';

/// Sourced reservation categories; unknown details remain absent.
enum UiBookingKind {
  hotel,
  restaurant,
  car,
  flight,
  train,
  bus,
  ferry,
  activity,
  event,
  other,
}

enum UiBookingStatus { confirmed, pending, cancelled, unknown }

/// One sourced reservation or ticket, without inferred details.
final class UiBookingBlock extends UiBlock {
  const UiBookingBlock({
    required String title,
    required this.kind,
    this.status = UiBookingStatus.unknown,
    this.code,
    this.start,
    this.end,
    this.guests,
    this.address,
    this.phone,
    this.url,
    this.price,
    this.notes,
    this.provider,
  }) : super(title: title);
  final UiBookingKind kind;
  final UiBookingStatus status;
  final String? code, start, end, address, phone, url, price, notes, provider;
  final int? guests;
}

UiBookingBlock parseUiBooking(Map<String, dynamic> map) {
  final kind = v.enumValue(map, 'kind', UiBookingKind.values);
  final start = map.containsKey('start')
      ? travelDate(map, 'start', dateOnly: kind == UiBookingKind.hotel)
      : null;
  var end = map.containsKey('end')
      ? travelDate(map, 'end', dateOnly: kind == UiBookingKind.hotel)
      : null;
  // A single-moment booking (a car return at 10:00) may repeat its start as
  // its end; that is not a range, so it shows as the start alone.
  if (end != null &&
      start != null &&
      (start.length == 10) == (end.length == 10) &&
      DateTime.parse(end).isAtSameMomentAs(DateTime.parse(start))) {
    end = null;
  }
  if (end != null &&
      (start == null ||
          (start.length == 10) != (end.length == 10) ||
          !DateTime.parse(end).isAfter(DateTime.parse(start)))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final guests = map['guests'];
  if (map.containsKey('guests') &&
      (guests is! int || guests < 1 || guests > 99)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiBookingBlock(
    title: travelText(map, 'title', 120),
    kind: kind,
    status: map.containsKey('status')
        ? v.enumValue(map, 'status', UiBookingStatus.values)
        : UiBookingStatus.unknown,
    code: travelOptional(map, 'code', 40),
    start: start,
    end: end,
    guests: guests as int?,
    address: travelOptional(map, 'address', 400),
    phone: map.containsKey('phone') ? travelPhone(map, 'phone') : null,
    url: travelUrl(map, 'url'),
    price: travelOptional(map, 'price', 40),
    notes: travelOptional(map, 'notes', 400),
    provider: travelOptional(map, 'provider', 80),
  );
}

List<String> plainUiBooking(UiBookingBlock block, UiPlainTextOptions options) =>
    [
      block.kind.name,
      if (block.status != UiBookingStatus.unknown) block.status.name,
      if (block.code != null) block.code!,
      if (block.start != null)
        '${block.start}${block.end == null ? '' : ' → ${block.end}'}',
      if (block.guests != null) 'Guests: ${block.guests}',
      if (block.provider != null) block.provider!,
      if (block.address != null) block.address!,
      if (block.phone != null) block.phone!,
      if (block.url != null) block.url!,
      if (block.price != null) block.price!,
      if (block.notes != null) block.notes!,
    ];

const uiBlockDefinition = UiBlockDefinition<UiBookingBlock>(
  type: 'booking',
  parse: parseUiBooking,
  plainText: plainUiBooking,
);
