// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import '../../flutter_test_config.dart' as suite;
import '../../helpers/deployment_fixtures.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // This cohort covers the cloud/store app. P7 made an absent build profile
  // local BYOK; keep that policy while giving cloud fixtures their backend.
  // Individual flavor tests can still select unconfigured or FOSS explicitly.
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  await suite.testExecutable(testMain);
}
