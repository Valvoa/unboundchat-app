// SPDX-License-Identifier: MIT
const driveWriteAccessMetadataKey = 'driveWriteAccess';
const driveWriteAccessVersionMetadataKey = 'driveWriteAccessVersion';
const driveWriteAccessRecordedAtMetadataKey = 'driveWriteAccessRecordedAt';
const driveWriteAccessVersion = 1;

enum DriveWriteEligibility {
  none,
  appCreated,
  userGranted;

  String get storageValue {
    return switch (this) {
      DriveWriteEligibility.none => 'none',
      DriveWriteEligibility.appCreated => 'app_created',
      DriveWriteEligibility.userGranted => 'user_granted',
    };
  }

  bool get allowsExternalWrite => switch (this) {
    DriveWriteEligibility.appCreated ||
    DriveWriteEligibility.userGranted => true,
    DriveWriteEligibility.none => false,
  };

  static DriveWriteEligibility fromStorageValue(Object? value) {
    final text = value?.toString().trim();
    return switch (text) {
      'app_created' => DriveWriteEligibility.appCreated,
      'user_granted' => DriveWriteEligibility.userGranted,
      _ => DriveWriteEligibility.none,
    };
  }
}

DriveWriteEligibility driveWriteEligibilityFromMetadata(
  Map<String, dynamic>? metadata,
) {
  if (metadata == null) return DriveWriteEligibility.none;
  return DriveWriteEligibility.fromStorageValue(
    metadata[driveWriteAccessMetadataKey],
  );
}

Map<String, dynamic> withDriveWriteEligibility({
  required Map<String, dynamic>? metadata,
  required DriveWriteEligibility eligibility,
  required DateTime recordedAt,
}) {
  final next = <String, dynamic>{...?metadata};
  if (!eligibility.allowsExternalWrite) {
    next.remove(driveWriteAccessMetadataKey);
    next.remove(driveWriteAccessVersionMetadataKey);
    next.remove(driveWriteAccessRecordedAtMetadataKey);
    return next;
  }
  next[driveWriteAccessMetadataKey] = eligibility.storageValue;
  next[driveWriteAccessVersionMetadataKey] = driveWriteAccessVersion;
  next[driveWriteAccessRecordedAtMetadataKey] = recordedAt
      .toUtc()
      .toIso8601String();
  return next;
}

Map<String, dynamic>? preserveDriveWriteEligibilityMetadata({
  required Map<String, dynamic>? providerMetadata,
  required Map<String, dynamic>? existingMetadata,
}) {
  final next = <String, dynamic>{...?providerMetadata};
  final eligibility = driveWriteEligibilityFromMetadata(existingMetadata);
  if (!eligibility.allowsExternalWrite) {
    return next.isEmpty ? null : next;
  }
  next[driveWriteAccessMetadataKey] = eligibility.storageValue;
  next[driveWriteAccessVersionMetadataKey] =
      existingMetadata?[driveWriteAccessVersionMetadataKey] ??
      driveWriteAccessVersion;
  final recordedAt = existingMetadata?[driveWriteAccessRecordedAtMetadataKey];
  if (recordedAt is String && recordedAt.trim().isNotEmpty) {
    next[driveWriteAccessRecordedAtMetadataKey] = recordedAt;
  }
  return next;
}
