// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../booking/travel_fields.dart';

/// A formatted source number and its optional source label.
final class UiContactPhone {
  const UiContactPhone({required this.number, this.label});
  final String number;
  final String? label;
}

/// A contact card with source text preserved for copy and search.
final class UiContactBlock extends UiBlock {
  UiContactBlock({
    required this.name,
    this.role,
    this.org,
    List<UiContactPhone> phones = const [],
    List<String> emails = const [],
    this.address,
    this.url,
    this.hours,
    this.note,
    this.whatsapp,
  }) : phones = List.unmodifiable(phones),
       emails = List.unmodifiable(emails);
  final String name;
  final String? role, org, address, url, hours, note, whatsapp;
  final List<UiContactPhone> phones;
  final List<String> emails;
}

UiContactBlock parseUiContact(Map<String, dynamic> map) {
  final emails = <String>[];
  if (map.containsKey('emails')) {
    for (final value in v.list(map, 'emails', 0, 3)) {
      if (value is! String) throw UiBlockInvalidReason.wrongType;
      if (value.length > 254 ||
          !RegExp(
            r'^[^\s@?&#%/:]+@[^\s@?&#%/:]+\.[^\s@?&#%/:]+$',
          ).hasMatch(value)) {
        throw UiBlockInvalidReason.outOfRange;
      }
      emails.add(value);
    }
  }
  return UiContactBlock(
    name: travelText(map, 'name', 80),
    role: travelOptional(map, 'role', 80),
    org: travelOptional(map, 'org', 80),
    phones: map.containsKey('phones')
        ? v
              .objects(map, 'phones', 0, 3)
              .map(
                (phone) => UiContactPhone(
                  number: travelPhone(phone, 'number'),
                  label: travelOptional(phone, 'label', 40),
                ),
              )
              .toList()
        : const [],
    emails: emails,
    address: travelOptional(map, 'address', 400),
    url: travelUrl(map, 'url'),
    hours: travelOptional(map, 'hours', 120),
    note: travelOptional(map, 'note', 300),
    whatsapp: map.containsKey('whatsapp') ? travelPhone(map, 'whatsapp') : null,
  );
}

List<String> plainUiContact(UiContactBlock block, UiPlainTextOptions options) =>
    [
      block.name,
      if (block.role != null) block.role!,
      if (block.org != null) block.org!,
      for (final phone in block.phones)
        '${phone.label == null ? '' : '${phone.label}: '}${phone.number}',
      ...block.emails,
      if (block.address != null) block.address!,
      if (block.url != null) block.url!,
      if (block.hours != null) block.hours!,
      if (block.note != null) block.note!,
      if (block.whatsapp != null) 'WhatsApp: ${block.whatsapp}',
    ];

const uiBlockDefinition = UiBlockDefinition<UiContactBlock>(
  type: 'contact',
  parse: parseUiContact,
  plainText: plainUiContact,
);
