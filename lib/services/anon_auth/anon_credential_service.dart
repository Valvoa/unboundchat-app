// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../sync/crypto_isolate.dart';
import 'package:uuid/uuid.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Credentials derived from a recovery phrase for anonymous authentication.
class AnonCredentials {
  /// Synthetic email for the configured authentication backend.
  final String email;

  /// Base64-encoded password derived from the phrase
  final String password;

  /// Salt for E2E encryption (deterministic from phrase)
  final Uint8List encryptionSalt;

  /// First 8 characters of the UUID for display purposes
  final String displayId;

  /// Full UUID derived from the phrase
  final String accountId;

  const AnonCredentials({
    required this.email,
    required this.password,
    required this.encryptionSalt,
    required this.displayId,
    required this.accountId,
  });
}

/// Service for deriving authentication credentials from a recovery phrase.
///
/// Uses PBKDF2-SHA256 with high iteration count to derive:
/// - Account UUID (for Supabase user identification)
/// - Password (for Supabase authentication)
/// - Encryption salt (for E2E sync encryption)
///
/// The same phrase will always produce the same credentials,
/// enabling account recovery on any device.
class AnonCredentialService {
  /// Domain for synthetic anonymous emails
  static String get emailDomain =>
      BackendBuildProfile.selected.anonymousEmailDomain;

  /// Salt used in the identity derivation (do not change - would break existing accounts)
  static const String _identityDerivationSalt = 'unboundchat-identity-v1';

  /// PBKDF2 iterations (higher = more secure but slower)
  /// Using 200k for recovery phrases (higher than typical passwords)
  static const int _pbkdf2Iterations = 200000;

  /// Total derived key length in bytes (64 bytes = 512 bits)
  /// Split into: 32 bytes UUID seed + 16 bytes password + 16 bytes encryption salt
  static const int _derivedKeyLength = 64;
  final _pbkdf2 = const IsolatePbkdf2(
    iterations: _pbkdf2Iterations,
    bits: _derivedKeyLength * 8,
  );

  /// UUID namespace for deterministic UUID generation
  static const String _uuidNamespace = '6ba7b810-9dad-11d1-80b4-00c04fd430c8';

  final _uuid = const Uuid();

  /// Derive all credentials from a normalized recovery phrase.
  ///
  /// The phrase should be normalized (lowercase, space-separated) before
  /// calling this method. Use [RecoveryPhraseService.normalizePhrase].
  ///
  /// Returns [AnonCredentials] containing:
  /// - Synthetic email for Supabase auth
  /// - Derived password
  /// - Encryption salt for E2E encryption
  /// - Display ID for UI
  Future<AnonCredentials> deriveCredentials(String normalizedPhrase) async {
    if (normalizedPhrase.isEmpty) {
      AppLogger.instance.event(
        LogEvents.authAnonymousCredentialsFailed,
        fields: {'reason': LogValue.token('empty_phrase')},
      );
      throw ArgumentError('Normalized phrase cannot be empty');
    }

    AppLogger.instance.event(
      LogEvents.authAnonymousCredentialsTrace,
      fields: {'phase': LogValue.token('pbkdf2_start')},
    );

    // Derive master key from phrase using PBKDF2
    final phraseBytes = utf8.encode(normalizedPhrase);
    final saltBytes = utf8.encode(_identityDerivationSalt);

    final secretKey = await _pbkdf2.deriveKey(
      secretKey: SecretKey(phraseBytes),
      nonce: saltBytes,
    );

    final derivedBytes = await secretKey.extractBytes();
    final keyData = Uint8List.fromList(derivedBytes);

    // Split derived key into components
    // Bytes 0-31: UUID seed
    // Bytes 32-47: Password seed
    // Bytes 48-63: Encryption salt
    final uuidSeed = keyData.sublist(0, 32);
    final passwordSeed = keyData.sublist(32, 48);
    final encryptionSalt = keyData.sublist(48, 64);

    // Generate deterministic UUID v5 from the seed
    final accountId = _generateDeterministicUuid(uuidSeed);

    // Create synthetic email
    final email = '$accountId@$emailDomain';

    // Create password from seed (base64 encoded)
    final password = base64Url.encode(passwordSeed);

    // Display ID is first 8 chars of UUID
    final displayId = accountId.substring(0, 8);

    AppLogger.instance.event(
      LogEvents.authAnonymousCredentialsTrace,
      fields: {'phase': LogValue.token('derived')},
    );

    return AnonCredentials(
      email: email,
      password: password,
      encryptionSalt: Uint8List.fromList(encryptionSalt),
      displayId: displayId,
      accountId: accountId,
    );
  }

  /// Generate a deterministic UUID from a seed.
  ///
  /// Uses UUID v5 (SHA-1 based) with a fixed namespace to ensure
  /// the same seed always produces the same UUID.
  String _generateDeterministicUuid(Uint8List seed) {
    // Convert seed to a string for UUID v5 input
    final seedString = base64.encode(seed);
    return _uuid.v5(_uuidNamespace, seedString);
  }

  /// Check if an email belongs to an anonymous account.
  static bool isAnonymousEmail(String? email) {
    if (email == null) return false;
    return email.endsWith('@$emailDomain');
  }

  /// Extract the account ID from an anonymous email.
  static String? extractAccountId(String? email) {
    if (email == null || !isAnonymousEmail(email)) return null;
    return email.split('@').first;
  }

  /// Extract the display ID from an anonymous email.
  static String? extractDisplayId(String? email) {
    final accountId = extractAccountId(email);
    if (accountId == null || accountId.length < 8) return null;
    return accountId.substring(0, 8);
  }
}
