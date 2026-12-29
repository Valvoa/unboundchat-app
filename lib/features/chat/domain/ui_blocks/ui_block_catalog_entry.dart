// SPDX-License-Identifier: MIT
/// Capability generations extend the catalog; the JSON envelope stays v1.
enum UiBlockCapability {
  v1,
  v2,
  v3;

  // Append new generations here; hints and the default app guide follow.
  static UiBlockCapability get current => values.last;
}

/// The sole model-facing contract, stored beside each block's parser.
class UiBlockCatalogEntry {
  const UiBlockCatalogEntry({
    required this.type,
    required this.introducedIn,
    required this.whenToUse,
    required this.schema,
    required this.limits,
    required this.example,
    this.legacyRelayLine,
    this.legacyAppLine,
  });

  final String type;
  final UiBlockCapability introducedIn;
  final String whenToUse;
  final String schema;
  final String limits;
  final String example;
  // Frozen wording is only used for v1 recipients. New types need neither.
  final String? legacyRelayLine;
  final String? legacyAppLine;
}

/// Visual preference is independent of the model runtime or chat transport.
enum UiBlockVisuals { off, less, normal }
