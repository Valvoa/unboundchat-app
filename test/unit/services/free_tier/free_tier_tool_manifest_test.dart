// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';

import '../../../../tool/generate_free_tier_tools.dart';
import '../../../helpers/public_copy.dart';

void main() {
  test(
    'proxy admits every shipped registry tool without admitting unknowns',
    () {
      final proxy = File(
        'supabase/functions/free-tier-proxy/index.ts',
      ).readAsStringSync();
      final existing = RegExp(r'"([a-z_]+)"')
          .allMatches(
            proxy
                .split('const ALLOWED_TOOL_NAMES = new Set([')[1]
                .split(']);')[0],
          )
          .map((match) => match[1]!)
          .toSet();
      if (proxy.contains('...CURRENT_TOOL_NAMES')) {
        final manifest = withoutLicenceLine(
          File(freeTierToolManifestPath).readAsStringSync(),
        );
        expect(manifest, renderFreeTierToolManifest());
        existing.addAll(
          (jsonDecode(
                    manifest.substring(
                      manifest.indexOf('['),
                      manifest.lastIndexOf(']') + 1,
                    ),
                  )
                  as List)
              .cast<String>(),
        );
      }
      expect(existing, containsAll(currentFreeTierToolNames()));
      expect(existing, containsAll(runtimeToolOrder));
      expect(existing, isNot(contains('unreviewed')));
      // All three ingress paths must retain the same closed name check.
      expect(
        RegExp(r'ALLOWED_TOOL_NAMES\.has\(name\)').allMatches(proxy).length,
        3,
      );
    },
  );
}
