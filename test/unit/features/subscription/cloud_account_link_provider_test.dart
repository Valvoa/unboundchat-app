// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/shared/providers/cloud_account_link_provider.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../../helpers/silent_error_log_capture.dart';
import '../../../widget/subscription/account_gate_fixture.dart';

void main() {
  final logs = SilentErrorLogCapture();
  setUp(() {
    logs.lines.clear();
    logs.install();
  });
  tearDown(logs.clear);
  for (final timedOut in [false, true]) {
    test(
      'capture ${timedOut ? 'timeout is unknown' : 'failure is failed'} and visible state is logged',
      () async {
        final container = ProviderContainer(
          overrides: [
            cloudAccountCaptureProvider.overrideWithValue(() async {
              if (timedOut) throw TimeoutException('private-canary');
              throw StateError('private-canary');
            }),
          ],
        );
        addTearDown(container.dispose);
        expect(
          await container
              .read(cloudAccountLinkProvider.notifier)
              .capture(SubscriptionStatus.free()),
          false,
        );
        expect(
          container.read(cloudAccountLinkProvider).phase,
          timedOut ? CloudAccountPhase.unknown : CloudAccountPhase.failed,
        );
        expect(
          logs.lines.join('\n'),
          contains('state=${timedOut ? 'unknown' : 'failed'}'),
        );
        expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      },
    );
  }
  test('account changes while confirming cannot produce done', () async {
    var signedIn = true;
    final pending = Completer<PurchaseLinkResult>();
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWith((_) => signedIn ? gateUser : null),
        cloudAccountConfirmProvider.overrideWithValue(() => pending.future),
      ],
    );
    addTearDown(container.dispose);
    final linking = container.read(cloudAccountLinkProvider.notifier).link();
    signedIn = false;
    container.invalidate(currentUserProvider);
    pending.complete(PurchaseLinkResult.done);
    expect(await linking, PurchaseLinkResult.unknown);
    expect(
      container.read(cloudAccountLinkProvider).phase,
      CloudAccountPhase.unknown,
    );
    expect(
      logs.lines.join('\n'),
      contains('subscription_purchase_ownership_unknown'),
    );
  });
}
