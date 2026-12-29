// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';
import '../../../helpers/process_cpu_time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    '210 sealed envelopes catch up within the desktop budget',
    () async {
      // Compile the decrypt/apply path before timing steady-state CPU work.
      // Encryption during seeding does not warm the receive path; otherwise
      // concurrent VM compiler threads dominate the first measured catch-up.
      await _catchUp(measure: false);
      await _catchUp(measure: true);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

Future<void> _catchUp({required bool measure}) async {
  final f = await runtimeTestFixture();
  try {
    f.mailbox.requireEraseBeforePublish = true;
    // A long-used install can retain 5,312 lifetime receipts. Reproduce that
    // protected index size rather than benchmarking a fresh installation.
    final replay = ReplayState(epoch: 1);
    for (var i = 1; i <= 5312; i++) {
      replay.accept(1, i, i.toRadixString(16).padLeft(32, '0'), '12' * 32);
    }
    final connector = f.mailbox.connector;
    await SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    ).transaction((s) async {
      s['streams'] = {connector.endpoint: replay.toJson()};
    });
    await connector.store.transaction((s) async {
      s['outbox'] = <Object?>[];
      s['pendingRequests'] = <String, dynamic>{};
      s['sentIds'] = <String>[];
      s['sendThrough'] = 5312;
    });
    f.mailbox.envelopes.clear();
    final list = (await connector.store.readSnapshot())['list'];
    await f.mailbox.reply('device_scope', {
      'endpoint': list['body']['devices'][0]['id'],
      'scope': mailboxScope,
    });
    await f.mailbox.seedReplies(
      'live',
      List.generate(
        180,
        (_) => {
          'type': 'live',
          'event': {
            'version': 2,
            'type': 'transient_status',
            'channelId': mailboxRoot,
            'conversationId': mailboxRoot,
            'status': 'working',
            'expiresAt': DateTime.now()
                .add(const Duration(minutes: 1))
                .millisecondsSinceEpoch,
          },
        },
      ),
    );
    await f.mailbox.seedReplies(
      'event',
      List.generate(30, (i) => mailboxTextEvent(i + 1)),
    );
    final logs = <String>[];
    Duration? cpuStarted, cpuElapsed;
    AppLogger.instance.installSessionSink((line) {
      logs.add(line);
      // Match the original mailbox budget's boundaries. runtime.start also
      // performs connection/bootstrap work before mailbox catch-up starts.
      if (line.contains('stage=mailbox_catch_up state=started')) {
        cpuStarted = processCpuTime();
      } else if (line.contains('stage=mailbox_catch_up state=ok')) {
        cpuElapsed = processCpuTime() - cpuStarted!;
      }
    });
    await f.runtime.start(runtimeTestRoutes);
    expect(cpuElapsed, isNotNull);
    final terminal = logs.singleWhere(
      (line) => line.contains('stage=mailbox_catch_up state=ok'),
    );
    final elapsed = int.parse(
      RegExp(r'durationMs=(\d+)').firstMatch(terminal)!.group(1)!,
    );
    final catchUpLogs = logs.sublist(
      logs.indexWhere(
        (line) => line.contains('stage=mailbox_catch_up state=started'),
      ),
      logs.indexOf(terminal),
    );
    final receives = catchUpLogs
        .where((line) => line.contains('stage=mailbox_receive'))
        .toList();
    final applies = catchUpLogs.where(
      (line) => line.contains('stage=mailbox_apply'),
    );
    int sum(Iterable<String> lines, String key) => lines.fold(
      0,
      (sum, line) =>
          sum + int.parse(RegExp('$key=(\\d+)').firstMatch(line)!.group(1)!),
    );
    // Content-free measurement survives reporter output as reproducible evidence.
    debugPrint(
      'CATCH_UP measured=$measure envelopes=210 elapsedMs=$elapsed cpuMs=${cpuElapsed!.inMilliseconds} '
      'receiveMs=${sum(receives, 'durationMs')} '
      'cryptoMs=${sum(receives, 'cryptoMs')} '
      'admissionMs=${sum(receives, 'admissionMs')} '
      'applyMs=${sum(applies, 'durationMs')}',
    );
    // Transport ACKs are also received between pages. Count the actual
    // fetch-page envelopes separately rather than treating ACKs as content.
    expect(
      sum(
        catchUpLogs.where((line) => line.contains('stage=mailbox_batch')),
        'count',
      ),
      210,
    );
    expect(receives.length, greaterThanOrEqualTo(210));
    expect(f.mailbox.firstRequestErasedThrough, greaterThanOrEqualTo(5523));
    expect(f.mailbox.peakReaders, 1);
    expect(
      (await f.runtime.repository.loadGatewayRecovery(
        'gw-vector',
      ))!.receiveCursor,
      30,
    );
    expect(await f.db.select(f.db.messages).get(), hasLength(30));
    expect(logs.join(), isNot(contains('PRIVATE-MATRIX')));
    // The 7 s desktop CPU budget gives room for loaded runs (5.05–5.67 s)
    // compared with calm medians (about 4.4–4.6 s). The nightly perf-trend run
    // detects performance drift.
    if (measure) {
      expect(cpuElapsed, lessThanOrEqualTo(const Duration(seconds: 7)));
    }
  } finally {
    await f.runtime.close();
    await f.db.close();
    AppLogger.instance.clearSessionSink();
  }
}
