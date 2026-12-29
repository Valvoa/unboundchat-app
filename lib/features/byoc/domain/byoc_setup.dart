// SPDX-License-Identifier: MIT
/// The two cloud accounts supported by the guided setup.
enum CloudChoice { hetzner, digitalOcean }

/// Screens are independent of cloud API and persistence types.
enum SetupStage { loading, choose, token, model, plan, create, done, cancelled }

/// These labels describe evidence from the saved journal, never elapsed time.
enum SetupProgress { creating, booting, waiting, deleting }

/// Safe UI outcomes. Raw exceptions and provider response text never reach UI.
enum SetupProblem {
  invalidToken,
  permissions,
  quota,
  agentLimitReached,
  guestQuotaDevice,
  guestQuotaNetwork,
  guestQuotaGlobal,
  rateLimited,
  unavailable,
  relayLimit,
  relayUnavailable,
  stoppedBeforeCreate,
  bootstrap,
  unknown,
  timedOut,
  conflict,
  storage,
}

/// A compatible region, image and size with a current API quote.
class ByocOffer {
  const ByocOffer({
    required this.region,
    required this.regionName,
    required this.size,
    required this.cores,
    required this.memoryGb,
    required this.image,
    required this.monthly,
    required this.currency,
    this.sharedCpu = true,
  });
  final String region;
  final String regionName;
  final String size;
  final int cores;
  final double memoryGb;
  final String image;
  final double monthly;
  final String currency;
  final bool sharedCpu;
}

/// Local secure storage is supplied by the account owner, never cloud sync.
abstract interface class ByocTokenStore {
  Future<String?> read(CloudChoice provider);
  Future<void> save(CloudChoice provider, String token);
  Future<void> delete(CloudChoice provider);
}

/// Allowlisted bootstrap report. Arbitrary script output never enters UI/logs.
enum SetupBootstrapStage { swap, install, gatewayEnrollment, other }

enum SetupBootstrapCode {
  outOfMemory,
  diskFull,
  downloadFailed,
  timedOut,
  other,
}

class SetupBootstrapFailure {
  SetupBootstrapFailure(String stage, String code)
    : stage = switch (stage) {
        'swap' => SetupBootstrapStage.swap,
        'install' => SetupBootstrapStage.install,
        'gateway_enrollment' => SetupBootstrapStage.gatewayEnrollment,
        _ => SetupBootstrapStage.other,
      },
      code = switch (code) {
        'out_of_memory' => SetupBootstrapCode.outOfMemory,
        'disk_full' => SetupBootstrapCode.diskFull,
        'download_failed' => SetupBootstrapCode.downloadFailed,
        'timed_out' => SetupBootstrapCode.timedOut,
        _ => SetupBootstrapCode.other,
      };
  final SetupBootstrapStage stage;
  final SetupBootstrapCode code;
  bool get needsBiggerServer =>
      code == SetupBootstrapCode.outOfMemory ||
      code == SetupBootstrapCode.diskFull;
}

String? setupProblemToken(SetupProblem? problem) => switch (problem) {
  SetupProblem.relayLimit => 'relay_limit',
  SetupProblem.relayUnavailable => 'relay_unavailable',
  SetupProblem.stoppedBeforeCreate => 'stopped_before_create',
  _ => problem?.name,
};
String bootstrapStageToken(SetupBootstrapStage stage) => switch (stage) {
  SetupBootstrapStage.gatewayEnrollment => 'gateway_enrollment',
  _ => stage.name,
};
String bootstrapCodeToken(SetupBootstrapCode code) => switch (code) {
  SetupBootstrapCode.outOfMemory => 'out_of_memory',
  SetupBootstrapCode.diskFull => 'disk_full',
  SetupBootstrapCode.downloadFailed => 'download_failed',
  SetupBootstrapCode.timedOut => 'timed_out',
  SetupBootstrapCode.other => 'other',
};
