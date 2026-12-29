// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import 'helpers/deployment_fixtures.dart';
import 'helpers/public_copy.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  setUpAll(() async {
    final root = await Directory(
      'build/test-run-owners',
    ).create(recursive: true);
    AgentRunRepository.executionLeaseDirectoryForTesting = await root
        .createTemp('owner-');
  });
  tearDownAll(() async {
    await AgentRunRepository.executionLeaseDirectoryForTesting?.delete(
      recursive: true,
    );
    AgentRunRepository.executionLeaseDirectoryForTesting = null;
  });
  const compiledProfile = String.fromEnvironment('UNBOUND_BACKEND_PROFILE');
  if (isPublicCopy && compiledProfile.isEmpty) {
    // The private gate compiles its production profile in, with Hermes off. A
    // plain run of the public copy starts every test with the invented one.
    final profile = BackendBuildProfile.fromValues({
      ...DeploymentFixtures.values('production'),
      BackendBuildProfileDefines.hermesEnvironment: 'off',
    });
    // `??=`: a folder's own config may have selected its profile already.
    void selectProfile() =>
        BackendBuildProfile.debugSelectedOverride ??= profile;
    selectProfile();
    setUp(selectProfile);
  }
  installPlatformFailureClassifier();
  AppMotionFx.debugAmbientLoopsEnabled = false;
  setUp(() => AppMotionFx.debugAmbientLoopsEnabled = false);
  setUp(SecureStorageReadCache.clearAll);
  tearDown(SecureStorageReadCache.clearAll);
  tearDown(() => AppMotionFx.debugAmbientLoopsEnabled = false);
  await testMain();
}
