// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Durable, privacy-preserving proof that a local workspace belongs to a
/// specific account.
///
/// Ownership used to be inferred from `subscription_cache.user_id`, which is
/// the only account identifier the local schema has ever carried — and sign-out
/// deletes it while leaving the workspace behind. A workspace that belonged to
/// account A could therefore present a cache naming only account B, and B
/// matching itself was treated as proof that B owned the data. That imported
/// A's private conversations into B's account with no user decision.
///
/// A label answers exactly one question — *is this workspace yours?* — and
/// deliberately cannot answer *whose is it?*:
///
/// * It is an HMAC, not a bare hash, keyed by a secret that never leaves the
///   device. Reading the database reveals an opaque value.
/// * The key is per install, so the same account on two devices produces two
///   unrelated labels. The label is useless for correlating devices or users,
///   including by whoever holds the database file.
/// * Verification is a comparison against a candidate user, so the set of
///   possible owners is never enumerable from stored state.
/// * Every failure mode — missing key, reinstalled app, database copied to
///   another device, restored backup — produces a mismatch, which callers must
///   treat as "ask the user" rather than "assume ownership".
class WorkspaceOwnershipLabel {
  const WorkspaceOwnershipLabel._();

  /// Bytes of the per-install secret. 256 bits matches the HMAC output and is
  /// generated from the platform CSPRNG.
  static const int secretLengthBytes = 32;

  /// Domain separator so this secret can never collide with another use of the
  /// same key material.
  static const String _domain = 'unboundchat-workspace-owner:v1';

  /// Generates a fresh install secret. Callers persist this in platform secure
  /// storage and must never log, sync, or export it.
  static String generateInstallSecret() {
    final random = Random.secure();
    final bytes = Uint8List(secretLengthBytes);
    for (var i = 0; i < secretLengthBytes; i++) {
      bytes[i] = random.nextInt(256);
    }
    return base64Url.encode(bytes);
  }

  /// Computes the label for [userId] under [installSecret].
  ///
  /// Returns the full digest rather than a truncated reference: this value
  /// gates access to another account's private data, so it is not the place to
  /// trade collision resistance for readability the way log references do.
  static String compute({
    required String installSecret,
    required String userId,
  }) {
    final key = base64Url.decode(installSecret);
    final mac = Hmac(sha256, key).convert(utf8.encode('$_domain|$userId'));
    return mac.toString();
  }

  /// Whether [candidateUserId] owns a workspace carrying [storedLabel].
  ///
  /// The comparison is constant time so a caller cannot learn the stored label
  /// one character at a time by timing repeated checks.
  static bool matches({
    required String installSecret,
    required String candidateUserId,
    required String storedLabel,
  }) {
    final expected = compute(
      installSecret: installSecret,
      userId: candidateUserId,
    );
    return _constantTimeEquals(expected, storedLabel);
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return difference == 0;
  }
}
