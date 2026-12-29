// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

/// Closed-fence payloads saved by the p168/p169 model evaluations. Their JSON
/// shape is exact; names, phone numbers and booking codes are invented.
List<Map<String, dynamic>> evalRejections() =>
    (jsonDecode(
              File(
                'test/unit/features/chat/ui_blocks/eval_rejections.json',
              ).readAsStringSync(),
            )
            as List)
        .cast<Map<String, dynamic>>();

/// Finds the original model payload without rewriting its JSON.
String evalSource(String type) =>
    evalRejections().singleWhere((row) => row['type'] == type)['source']
        as String;
