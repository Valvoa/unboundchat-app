// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

/// Validation and verified-engine projection still owned by the repository.
final class HermesTopologyStoreHooks {
  const HermesTopologyStoreHooks({
    required this.validateId,
    required this.validateDisplayName,
    required this.engineSnapshotSettings,
  });

  final void Function(String) validateId;
  final void Function(String) validateDisplayName;
  final Value<String?> Function(String) engineSnapshotSettings;
}
