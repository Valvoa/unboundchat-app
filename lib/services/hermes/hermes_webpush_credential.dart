// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Validates the opaque WebPush credential before sending it to the relay.
void validateHermesWebPushCredential(String value) {
  if (value.length > 8192) throw ArgumentError('Invalid push credential');
  final raw = jsonDecode(value);
  if (raw is! Map<String, dynamic> ||
      raw.length != 3 ||
      raw['endpoint'] is! String ||
      raw['p256dh'] is! String ||
      raw['auth'] is! String) {
    throw ArgumentError('Invalid push credential');
  }
  final endpoint = Uri.tryParse(raw['endpoint'] as String);
  if (endpoint == null ||
      endpoint.scheme != 'https' ||
      endpoint.host.isEmpty ||
      endpoint.userInfo.isNotEmpty ||
      endpoint.hasFragment ||
      (raw['endpoint'] as String).length > 4096 ||
      !RegExp(r'^[A-Za-z0-9_-]{87}$').hasMatch(raw['p256dh'] as String) ||
      !RegExp(r'^[A-Za-z0-9_-]{22}$').hasMatch(raw['auth'] as String)) {
    throw ArgumentError('Invalid push credential');
  }
}
