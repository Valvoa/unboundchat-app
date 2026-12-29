// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

const String _logRefSalt = 'unboundchat-log-ref:v1:';

final RegExp _uuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  caseSensitive: false,
);
final RegExp _ulidPattern = RegExp(
  r'^[0-9A-HJKMNP-TV-Z]{26}$',
  caseSensitive: false,
);
final RegExp _syncRunPattern = RegExp(r'^[1-9a-z][0-9a-z]{9,12}$');
final RegExp _agentMemoryTokenPattern = RegExp(
  r'^[a-z][a-z0-9]*(?:\.[a-z][a-z0-9]*)+$',
);
final RegExp _decimalRowIdPattern = RegExp(r'^[0-9]+$');
final RegExp _gatewayPattern = RegExp(
  r'^gw-[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$',
);
final RegExp _bindingPattern = RegExp(r'^gw-[A-Za-z0-9_-]{1,80}$');
final RegExp _opaquePattern = RegExp(r'^[A-Za-z0-9+/_-]+={0,2}$');
final RegExp _opaqueHasLetter = RegExp(r'[A-Za-z]');
final RegExp _opaqueHasDigit = RegExp(r'[0-9]');

/// Computes a bounded SHA-256 reference using the caller's compatibility salt.
String logRefDigest(String raw, {required String salt, int chars = 10}) {
  final digest = sha256.convert(utf8.encode('$salt$raw'));
  return digest.toString().substring(0, chars);
}

/// A privacy-safe, stable reference to an identifier.
///
/// References deliberately use the constant, versioned salt
/// [_logRefSalt] because their purpose is cross-device
/// correlation: the same row pushed by one device must have the same reference
/// when another device reports that it never arrived. A per-install salt would
/// make that comparison impossible without protecting low-entropy inputs. The
/// resistance to a dictionary attack comes from input entropy, not salt scope:
/// row id `47` remains trivial to recover from logs on the installation that
/// also holds its salt. The constructors therefore enforce identifier shape,
/// and local row ids are represented only by coarse buckets.
extension type const LogRef._(String token) {
  /// Hashes a UUID, ULID, or server sync id after validating its shape.
  ///
  /// A value that is not a high-entropy identifier becomes `malformed` and is
  /// never passed to the digest.
  factory LogRef.uuid(Object? value) {
    if (value == null) return const LogRef._('none');
    final raw = value.toString();
    if (raw.isEmpty) return const LogRef._('empty');

    var candidate = raw;
    if (raw.startsWith('{') && raw.endsWith('}')) {
      candidate = raw.substring(1, raw.length - 1);
    } else if (raw.startsWith('{') || raw.endsWith('}')) {
      return const LogRef._('malformed');
    }

    if (!_uuidPattern.hasMatch(candidate) &&
        !_ulidPattern.hasMatch(candidate)) {
      return const LogRef._('malformed');
    }
    return LogRef._(logRefDigest(raw, salt: _logRefSalt));
  }

  /// Hashes the lowercase base-36 timestamp token used for a sync cycle.
  ///
  /// Current tokens are ten characters. The upper bound covers the complete
  /// positive timestamp range supported by [DateTime] as the value grows.
  factory LogRef.syncRun(String? value) {
    if (value == null) return const LogRef._('none');
    if (!_syncRunPattern.hasMatch(value)) {
      return const LogRef._('malformed');
    }
    return LogRef._(logRefDigest(value, salt: _logRefSalt));
  }

  /// Hashes UUID-backed agent memories and reserved dotted memory tokens.
  factory LogRef.agentMemory(Object? value) {
    final uuidRef = LogRef.uuid(value);
    if (uuidRef.token != 'malformed') return uuidRef;

    final raw = value.toString();
    if (raw.length < 8 ||
        raw.length > 64 ||
        !_agentMemoryTokenPattern.hasMatch(raw)) {
      return const LogRef._('malformed');
    }
    return LogRef._(logRefDigest(raw, salt: _logRefSalt));
  }

  /// Hashes UUID-backed agent runs or buckets a legacy decimal row id.
  factory LogRef.agentRun(Object? value) {
    if (value == null) return LogRef.uuid(value);
    final raw = value.toString();
    if (!_decimalRowIdPattern.hasMatch(raw)) return LogRef.uuid(value);

    final rowId = int.tryParse(raw);
    if (rowId == null) return const LogRef._('malformed');
    return LogRef.rowId(rowId);
  }

  /// Hashes legacy UUID/ULID gateways and protocol-valid `gw-` identifiers.
  ///
  /// Relay gateway IDs allow dots and up to 120 characters; encrypted bindings
  /// allow up to 80 suffix characters, including leading/trailing `_` and `-`.
  /// These typed namespaces do not require the mixed character classes used by
  /// [LogRef.opaque]. Keep the same salt and raw input for cross-mode correlation.
  factory LogRef.gateway(Object? value) {
    final uuidRef = LogRef.uuid(value);
    if (uuidRef.token != 'malformed') return uuidRef;
    if (value is! String ||
        !((value.length <= 120 && _gatewayPattern.hasMatch(value)) ||
            _bindingPattern.hasMatch(value))) {
      return const LogRef._('malformed');
    }
    return LogRef._(logRefDigest(value, salt: _logRefSalt));
  }

  /// Hashes a machine-generated opaque token of at least [minLength].
  ///
  /// Reserved for machine-generated tokens (hex ids, base64/base64url values,
  /// vendor request ids). Shorter, out-of-alphabet, or single-character-class
  /// values become `malformed` and are never passed to the digest.
  ///
  /// The mixed letters-and-digits requirement is what keeps the constant salt
  /// honest: an all-letter value of sufficient length is overwhelmingly likely
  /// to be human-authored (a passphrase, a name, a word list), and a constant
  /// salt over a human-authored value is dictionary-recoverable by anyone
  /// holding the log. Machine-generated tokens essentially always carry both
  /// classes. This is a shape heuristic, not an entropy measurement — it stops
  /// the accidental case, so do not reach for this constructor when a typed
  /// alternative such as [LogRef.uuid] or [LogRef.rowId] fits.
  factory LogRef.opaque(Object? value, {int minLength = 16}) {
    if (value == null) return const LogRef._('none');
    final raw = value.toString();
    if (raw.isEmpty) return const LogRef._('empty');
    if (raw.length < minLength ||
        !_opaquePattern.hasMatch(raw) ||
        !_opaqueHasLetter.hasMatch(raw) ||
        !_opaqueHasDigit.hasMatch(raw)) {
      return const LogRef._('malformed');
    }
    return LogRef._(logRefDigest(raw, salt: _logRefSalt));
  }

  /// Represents a local autoincrement id without hashing its recoverable value.
  factory LogRef.rowId(int? id) {
    if (id == null) return const LogRef._('unset');
    if (id <= 0) return const LogRef._('set');
    if (id < 100) return const LogRef._('lt100');
    if (id < 10000) return const LogRef._('lt10k');
    return const LogRef._('ge10k');
  }
}
