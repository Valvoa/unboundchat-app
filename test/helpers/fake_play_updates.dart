// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/update/play_update_port.dart';

enum FakeUpdateAvailability {
  updateAvailable,
  updateNotAvailable,
  developerTriggeredUpdateInProgress,
  unknown,
}

enum FakeInstallStatus { downloaded, unknown }

class FakePlayUpdates implements PlayUpdatePort {
  FakeUpdateAvailability availability = FakeUpdateAvailability.updateAvailable;
  FakeInstallStatus status = FakeInstallStatus.unknown;
  int priority = 0;
  int versionCode = 2;
  bool flexibleAllowed = true;
  bool immediateAllowed = true;
  Object? error;
  int checks = 0;
  int flexibleStarts = 0;
  int immediateStarts = 0;
  int completions = 0;
  Future<StoreUpdate>? pendingCheck;
  Future<PlayUpdateResult>? pendingDownload;
  PlayUpdateResult flowResult = PlayUpdateResult.success;

  @override
  Future<StoreUpdate> checkForUpdate() async {
    checks++;
    if (error != null) throw error!;
    if (pendingCheck != null) return pendingCheck!;
    return StoreUpdate(
      available: availability == FakeUpdateAvailability.updateAvailable,
      availabilityKnown: availability != FakeUpdateAvailability.unknown,
      inProgress:
          availability ==
          FakeUpdateAvailability.developerTriggeredUpdateInProgress,
      immediateAllowed: immediateAllowed,
      flexibleAllowed: flexibleAllowed,
      downloaded: status == FakeInstallStatus.downloaded,
      versionCode: versionCode,
      priority: priority,
    );
  }

  @override
  Future<PlayUpdateResult> startFlexibleUpdate() async {
    flexibleStarts++;
    return pendingDownload ?? flowResult;
  }

  @override
  Future<PlayUpdateResult> performImmediateUpdate() async {
    immediateStarts++;
    return flowResult;
  }

  @override
  Future<void> completeFlexibleUpdate() async => completions++;
}
