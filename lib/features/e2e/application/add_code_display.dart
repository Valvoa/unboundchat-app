// SPDX-License-Identifier: MIT
/// Protocol SAS bytes remain lowercase hex. Both displays use this one
/// formatter so casing and grouping cannot differ between A and B.
String formatAddCodeSas(String sas) {
  if (!RegExp(r'^[a-f0-9]{12}$').hasMatch(sas)) {
    throw const FormatException('invalid_sas');
  }
  final display = sas.toUpperCase();
  return '${display.substring(0, 4)}-${display.substring(4, 8)}-'
      '${display.substring(8)}';
}
