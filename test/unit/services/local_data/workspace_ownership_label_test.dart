// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/local_data/workspace_ownership_label.dart';

void main() {
  group('WorkspaceOwnershipLabel', () {
    const userA = 'a0000000-0000-4000-8000-000000000001';
    const userB = 'b0000000-0000-4000-8000-000000000002';

    test('a label verifies for its own account and no other', () {
      final secret = WorkspaceOwnershipLabel.generateInstallSecret();
      final label = WorkspaceOwnershipLabel.compute(
        installSecret: secret,
        userId: userA,
      );

      expect(
        WorkspaceOwnershipLabel.matches(
          installSecret: secret,
          candidateUserId: userA,
          storedLabel: label,
        ),
        isTrue,
      );
      expect(
        WorkspaceOwnershipLabel.matches(
          installSecret: secret,
          candidateUserId: userB,
          storedLabel: label,
        ),
        isFalse,
        reason: 'the account that signed in after a sign-out must not verify',
      );
    });

    test('the same account produces unrelated labels per install', () {
      // Per-install keying is what stops a label from being a cross-device
      // correlation handle for the account it describes.
      final secretOne = WorkspaceOwnershipLabel.generateInstallSecret();
      final secretTwo = WorkspaceOwnershipLabel.generateInstallSecret();

      final labelOne = WorkspaceOwnershipLabel.compute(
        installSecret: secretOne,
        userId: userA,
      );
      final labelTwo = WorkspaceOwnershipLabel.compute(
        installSecret: secretTwo,
        userId: userA,
      );

      expect(labelOne, isNot(labelTwo));
      expect(
        WorkspaceOwnershipLabel.matches(
          installSecret: secretTwo,
          candidateUserId: userA,
          storedLabel: labelOne,
        ),
        isFalse,
        reason: 'a database copied to another device must not verify there',
      );
    });

    test('a label never contains the account it describes', () {
      final secret = WorkspaceOwnershipLabel.generateInstallSecret();
      final label = WorkspaceOwnershipLabel.compute(
        installSecret: secret,
        userId: userA,
      );

      expect(label, isNot(contains(userA)));
      expect(
        label,
        hasLength(64),
        reason: 'full SHA-256 digest, not truncated',
      );
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(label), isTrue);
    });

    test('install secrets are distinct per generation', () {
      final secrets = List.generate(
        16,
        (_) => WorkspaceOwnershipLabel.generateInstallSecret(),
      ).toSet();
      expect(secrets, hasLength(16));
    });
  });
}
