// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('classifier installation and backend validation precede startup', () {
    final source = File('lib/main.dart').readAsStringSync();
    final mainStart = source.indexOf('void main() {');
    expect(mainStart, isNonNegative);
    final body = source.substring(mainStart + 'void main() {'.length);
    final firstStatements = body
        .trimLeft()
        .split('\n')
        .take(2)
        .map((line) => line.trim());

    expect(firstStatements, [
      'installPlatformFailureClassifier();',
      'BackendBuildProfile.validateSelected();',
    ]);
    expect(
      source.indexOf('BackendBuildProfile.validateSelected();'),
      lessThan(source.indexOf('DateTime.now()', mainStart)),
    );
    expect(
      source.indexOf('BackendBuildProfile.validateSelected();'),
      lessThan(source.indexOf('AgentTestConfig.isActive', mainStart)),
    );
  });

  test('service config getters share the checked profile', () {
    final sources = <String, String>{
      'app config': File('lib/core/config/app_config.dart').readAsStringSync(),
      'API constants': File(
        'lib/core/constants/api_constants.dart',
      ).readAsStringSync(),
      'Supabase': File(
        'lib/services/analytics/supabase_config.dart',
      ).readAsStringSync(),
      'Sentry': File(
        'lib/services/analytics/sentry_config.dart',
      ).readAsStringSync(),
      'Google auth': File(
        'lib/services/sync/sync_auth_service.dart',
      ).readAsStringSync(),
    };

    for (final entry in sources.entries) {
      expect(
        entry.value,
        contains('BackendBuildProfile.selected'),
        reason: entry.key,
      );
    }
  });

  test('a release build cannot consume the mutable test profile seam', () {
    final source = File(
      'lib/core/config/backend_build_profile.dart',
    ).readAsStringSync();

    expect(source, contains("bool.fromEnvironment('dart.vm.product')"));
    expect(source, contains('isProduct && debugOverride != null'));
    expect(
      source.indexOf('isProduct && debugOverride != null'),
      lessThan(source.indexOf('debugOverride ?? _compileTimeSelected')),
    );
  });
}
