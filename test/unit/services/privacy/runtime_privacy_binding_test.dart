// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import '../../../helpers/runtime_privacy_fixture.dart';

void main() {
  const identity = LocalDataIdentity.guest();
  Matcher changed() => isA<AiTransferAdmissionException>().having(
    (error) => error.reason,
    'known unsent reason',
    AiTransferAdmissionFailure.contextChanged,
  );
  AgentRunCancellationToken token(RuntimePrivacyFixture fixture) {
    final value = AgentRunCancellationToken(
      runId: 1,
      syncId: 'privacy-owned-fixture',
      localDataIdentity: fixture.identity,
      admissionBarrier: fixture.barrier,
    );
    addTearDown(value.dispose);
    return value;
  }

  test('production admission refuses an unbound policy', () {
    final fixture = RuntimePrivacyFixture(identity);
    expect(token(fixture).requirePrivacyCurrent, throwsA(changed()));
  });
  test(
    'binding retains saved false independently of model capability',
    () async {
      final fixture = RuntimePrivacyFixture(identity);
      final request = await fixture.read(identity);
      final owner = token(fixture)..bindPrivacyPolicy(request);
      expect(owner.zdrEnabled, isFalse);
      expect(owner.requestIsCurrent, isTrue);
      request.requireRecipient(zeroRetentionQualified: false);
    },
  );
  test(
    'saved true refuses an unqualified recipient without downgrade',
    () async {
      final fixture = RuntimePrivacyFixture(identity, enabled: true);
      final request = await fixture.read(identity);
      final owner = token(fixture)..bindPrivacyPolicy(request);
      expect(
        () => request.requireRecipient(zeroRetentionQualified: false),
        throwsA(
          isA<AiTransferAdmissionException>().having(
            (error) => error.reason,
            'recipient refusal',
            AiTransferAdmissionFailure.retentionUnavailable,
          ),
        ),
      );
      expect(owner.zdrEnabled, isTrue);
      request.requireRecipient(zeroRetentionQualified: true);
    },
  );
  test('cancelled startup cannot bind late privacy authority', () async {
    final fixture = RuntimePrivacyFixture(identity);
    final request = await fixture.read(identity);
    final owner = token(fixture)..cancel();
    expect(
      () => owner.bindPrivacyPolicy(request),
      throwsA(isA<AgentRunCancelledException>()),
    );
    expect(owner.privacyPolicy, isNull);
  });
  test(
    'another namespace cannot bind and a successful binding is one time',
    () async {
      final fixture = RuntimePrivacyFixture(identity);
      final request = await fixture.read(identity);
      final other = RuntimePrivacyFixture(
        LocalDataIdentity.authenticated('synthetic-other-owner'),
      );
      expect(() => token(other).bindPrivacyPolicy(request), throwsA(changed()));
      final owner = token(fixture)..bindPrivacyPolicy(request);
      expect(() => owner.bindPrivacyPolicy(request), throwsA(changed()));
    },
  );
  test(
    'activity before binding cannot acquire late privacy authority',
    () async {
      final fixture = RuntimePrivacyFixture(identity);
      final request = await fixture.read(identity);
      final owner = token(fixture);
      expect(owner.transferOperation, isNull);
      expect(() => owner.bindPrivacyPolicy(request), throwsA(changed()));
    },
  );
  test(
    'child inherits exact policy while parent cancellation remains local',
    () async {
      final fixture = RuntimePrivacyFixture(identity, enabled: true);
      final request = await fixture.read(identity);
      final parent = token(fixture)..bindPrivacyPolicy(request);
      final child = token(fixture)..bindPrivacyPolicy(parent.privacyPolicy!);
      parent.cancel();
      expect(identical(child.privacyPolicy, request), isTrue);
      expect(child.requestIsCurrent, isTrue);
      await fixture.setEnabled(false);
      expect(child.requestIsCurrent, isFalse);
      expect(
        child.zdrEnabled,
        isTrue,
        reason:
            'A settings edit invalidates, never rewrites the captured policy.',
      );
      expect(child.requirePrivacyCurrent, throwsA(changed()));
    },
  );
  test(
    'same identity graph replacement rejects captured policy and cleanup stays owned',
    () async {
      final fixture = RuntimePrivacyFixture(identity);
      final request = await fixture.read(identity);
      final owner = token(fixture)..bindPrivacyPolicy(request);
      await fixture.barrier.closeAndWait();
      fixture.barrier.open(identity);
      expect(owner.requestIsCurrent, isFalse);
      expect(owner.requirePrivacyCurrent, throwsA(changed()));
    },
  );
  test(
    'notifier disposal invalidates captured request without retired ref reads',
    () async {
      final fixture = RuntimePrivacyFixture(identity);
      final owner = token(fixture)
        ..bindPrivacyPolicy(await fixture.read(identity));
      fixture.dispose();
      expect(owner.requestIsCurrent, isFalse);
      expect(owner.requirePrivacyCurrent, throwsA(changed()));
    },
  );
}
