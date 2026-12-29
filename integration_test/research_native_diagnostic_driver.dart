// SPDX-License-Identifier: MIT
// Host driver preserves synthetic metadata even when native tests fail.
import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

Future<void> main() async {
  final destination = Platform.environment['UNBOUND_NATIVE_DIAGNOSTIC_RECEIPT'];
  if (destination == null || !File(destination).isAbsolute) {
    throw StateError('diagnostic_receipt_requires_absolute_path');
  }
  if (await FileSystemEntity.type(destination, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw StateError('diagnostic_receipt_already_exists');
  }
  await integrationDriver(
    timeout: const Duration(minutes: 5),
    writeResponseOnFailure: true,
    responseDataCallback: (data) async {
      if (data == null ||
          data['classification'] != 'synthetic_native_only' ||
          data['cases'] is! List) {
        throw StateError('diagnostic_response_identity');
      }
      final cases = data['cases'] as List;
      const fields = {
        'id',
        'ok',
        'timed_out',
        'cancelled',
        'elapsed_ms',
        'rpc_calls',
      };
      const identifiers = {
        'fixed_pdf_bytes',
        'native_network_denied',
        'synchronous_loop_cancelled',
        'stopped_loop_recovery',
        'synchronous_loop_timeout',
        'synchronous_loop_recovery',
        'sibling_loop_timeout',
        'sibling_survives_loop',
        'real_pdf_library',
        'real_sheet_library',
        'date_probe_cold',
        'date_probe_warm',
        'bootstrap_rpc',
        'bootstrap_recovery',
        'zero_rpc_initialization_stall',
        'initialization_recovery',
        'pending_rpc_cancelled',
        'cancellation_recovery',
        'corrupt_module',
        'corrupt_module_recovery',
      };
      if (cases.length > identifiers.length ||
          cases.map((row) => row is Map ? row['id'] : null).toSet().length !=
              cases.length ||
          cases.any(
            (row) =>
                row is! Map ||
                row.keys.any((key) => !fields.contains(key)) ||
                !identifiers.contains(row['id']) ||
                row['ok'] is! bool ||
                row['timed_out'] is! bool ||
                row['cancelled'] is! bool ||
                row['elapsed_ms'] is! int ||
                (row['elapsed_ms'] as int) < 0 ||
                (row.containsKey('rpc_calls') &&
                    (row['rpc_calls'] is! int ||
                        (row['rpc_calls'] as int) < 0)),
          )) {
        throw StateError('diagnostic_response_shape');
      }
      await File(destination).writeAsString(
        jsonEncode({
          'classification': 'synthetic_native_only',
          'cases': cases,
          'expected_case_ids': identifiers.toList(),
          'missing_case_ids': identifiers
              .difference(
                cases.map((row) => (row as Map)['id'] as String).toSet(),
              )
              .toList(),
          'historical_cause_proven': false,
          'inference_calls': 0,
        }),
        flush: true,
      );
    },
  );
}
