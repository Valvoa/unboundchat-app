// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';

import '../../../../helpers/research_native/held_code_owner_fixture.dart';

void main() {
  test(
    'unknown guardian retirement is reported before actual exit and retains debt',
    () async {
      final root = await Directory.systemTemp.createTemp('owner-unknown-');
      final guardian = File('${root.path}/code_process_owner.mjs');
      final release = File('${root.path}/release');
      // A scripted trusted pipe tests the Dart join, not native kernel proof.
      await File('${root.path}/unknown-on-close').writeAsString('unknown');
      await guardian.writeAsString(heldCodeOwnerFixtureScript);
      final owner = await CodeSandboxProcessOwner.start(
        node: Platform.environment['UNBOUND_RESEARCH_TEST_NODE']!,
        guardian: guardian.path,
        lifetime: const Duration(seconds: 40),
      );
      var retired = false;
      unawaited(owner.actualRetirement.then<void>((_) => retired = true));
      try {
        await expectLater(
          owner.close().timeout(const Duration(seconds: 1)),
          throwsA(
            isA<CodeSandboxOwnershipException>().having(
              (error) => error.reason,
              'unknown retirement reason',
              CodeSandboxOwnershipReason.proofLost,
            ),
          ),
        );
        expect(retired, false, reason: 'Unknown is not actual retirement.');
      } finally {
        await release.writeAsString('release');
        await owner.actualRetirement.timeout(const Duration(seconds: 5));
        await root.delete(recursive: true);
      }
      expect(retired, true);
    },
    skip:
        !Platform.isLinux ||
        Platform.environment['UNBOUND_RESEARCH_TEST_NODE'] == null,
  );
}
