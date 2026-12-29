// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_validation.dart' as v;

/// Ticket facts must remain exact: reject excess text rather than abbreviating.
String travelText(Map<String, dynamic> map, String key, int cap) {
  final value = v.text(map, key, truncate: false);
  if (value.isEmpty || value.runes.length > cap) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

String? travelOptional(Map<String, dynamic> map, String key, int cap) =>
    map.containsKey(key) ? travelText(map, key, cap) : null;

String? travelUrl(Map<String, dynamic> map, String key) {
  if (!map.containsKey(key)) return null;
  final raw = v.required(map, key);
  if (raw is! String) throw UiBlockInvalidReason.wrongType;
  final uri = Uri.tryParse(raw);
  if (raw.length > 2048 ||
      RegExp(r'\s').hasMatch(raw) ||
      uri == null ||
      !['https', 'http'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return raw;
}

String travelPhone(Map<String, dynamic> map, String key) {
  final phone = travelText(map, key, 40);
  final digits = phone.replaceAll(RegExp(r'\D'), '');
  if (!RegExp(r'^\+?[0-9 ()\-.]+$').hasMatch(phone) ||
      digits.length < 3 ||
      digits.length > 15) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return phone;
}

/// Links use dial-safe characters; visible text retains the source formatting.
Uri travelTelephone(String phone) =>
    Uri(scheme: 'tel', path: phone.replaceAll(RegExp(r'[^+0-9]'), ''));

Uri travelWhatsapp(String phone) =>
    Uri.https('wa.me', '/${phone.replaceAll(RegExp(r'\D'), '')}');

/// Validates the calendar as well as ISO shape (DateTime normalizes bad days).
String travelDate(
  Map<String, dynamic> map,
  String key, {
  bool dateOnly = false,
}) {
  final source = travelText(map, key, 40);
  final date = RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(source);
  final shape = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:\d{2})$',
  );
  if (!(date && dateOnly) && !shape.hasMatch(source)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  final wall = DateTime.tryParse(source.substring(0, 10));
  if (wall == null ||
      wall.year != int.parse(source.substring(0, 4)) ||
      wall.month != int.parse(source.substring(5, 7)) ||
      wall.day != int.parse(source.substring(8, 10))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  if (!date) {
    final offset = RegExp(r'[+-](\d{2}):(\d{2})$').firstMatch(source);
    if (int.parse(source.substring(11, 13)) > 23 ||
        int.parse(source.substring(14, 16)) > 59 ||
        (source.length > 19 &&
            source[16] == ':' &&
            int.parse(source.substring(17, 19)) > 59) ||
        (offset != null &&
            (int.parse(offset[1]!) > 23 || int.parse(offset[2]!) > 59)) ||
        DateTime.tryParse(source) == null) {
      throw UiBlockInvalidReason.outOfRange;
    }
  }
  return source;
}

/// Wall time is deliberately independent of the device's local timezone.
DateTime travelWallTime(String source) {
  final wall = source.replaceFirst(RegExp(r'(Z|[+-]\d{2}:\d{2})$'), '');
  // UTC carries the supplied fields without the device's DST normalizing a
  // clock that is valid at the destination but missing on the device.
  return DateTime.parse('${wall.length == 10 ? '${wall}T00:00:00' : wall}Z');
}

String travelOffset(String source) =>
    RegExp(r'(Z|[+-]\d{2}:\d{2})$').firstMatch(source)?[0] ?? '';
