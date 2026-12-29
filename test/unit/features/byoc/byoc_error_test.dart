// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'fixtures.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';

void main() {
  test('admission limits have four distinct safe problems', () {
    expect(
      mapByocProblem(const ByocException(ByocFailure.agentLimitReached)),
      SetupProblem.agentLimitReached,
    );
    expect(
      mapByocProblem(
        const BootAdmissionException(BootAdmissionFailure.deviceQuota),
      ),
      SetupProblem.guestQuotaDevice,
    );
    expect(
      mapByocProblem(
        const BootAdmissionException(BootAdmissionFailure.networkQuota),
      ),
      SetupProblem.guestQuotaNetwork,
    );
    expect(
      mapByocProblem(
        const BootAdmissionException(BootAdmissionFailure.globalQuota),
      ),
      SetupProblem.guestQuotaGlobal,
    );
    expect(
      mapByocProblem(const ByocException(ByocFailure.insufficientQuota)),
      SetupProblem.quota,
    );
  });
  final cases = <ByocException, SetupProblem>{
    const ByocException(
      ByocFailure.unknown,
      relayError: BootRelayError.rateLimited,
      httpStatus: 429,
    ): SetupProblem.rateLimited,

    const ByocException(ByocFailure.invalidToken, httpStatus: 401):
        SetupProblem.invalidToken,
    const ByocException(ByocFailure.invalidToken, httpStatus: 403):
        SetupProblem.permissions,
    const ByocException(ByocFailure.insufficientQuota): SetupProblem.quota,
    const ByocException(ByocFailure.insufficientQuota, httpStatus: 403):
        SetupProblem.quota,
    const ByocException(ByocFailure.locationUnavailable):
        SetupProblem.unavailable,
    const ByocException(ByocFailure.rateLimited): SetupProblem.rateLimited,
    const ByocException(ByocFailure.unknown): SetupProblem.stoppedBeforeCreate,
    const ByocException(ByocFailure.unknown, timedOut: true):
        SetupProblem.timedOut,
    const ByocException(ByocFailure.confirmationRequired):
        SetupProblem.conflict,
    const ByocException(ByocFailure.stateConflict): SetupProblem.conflict,
  };
  for (final entry in cases.entries) {
    test('${entry.value} gives a safe outcome and never creates', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = SetupFixture();
      fixture.cloud.failure = entry.key;
      final controller = fixture.controller();
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('private-token', remember: false);
      await chooseFixtureModel(controller);
      expect(controller.failure, entry.value);
      expect(controller.stage, SetupStage.token);
      expect(fixture.cloud.serverCreates, 0);
      expect(
        lines.any(
          (line) =>
              line.contains('byoc_token') &&
              line.contains(entry.key.timedOut ? 'timed_out' : 'failed') &&
              line.contains(entry.key.errorCode),
        ),
        isTrue,
      );
      final problemToken = entry.value.name.replaceAllMapped(
        RegExp('[A-Z]'),
        (m) => '_${m[0]!.toLowerCase()}',
      );
      expect(
        lines.any(
          (line) =>
              line.contains('byoc_outcome') &&
              line.contains('problem=$problemToken') &&
              line.contains('errorCode=${entry.key.errorCode}'),
        ),
        isTrue,
      );
      expect(lines.any((line) => line.contains('private-token')), isFalse);
      controller.dispose();
    });
  }
}
