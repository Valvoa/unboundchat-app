// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';

import '../../../../helpers/guardian_transport_fixture.dart';

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  for (final mode in ['cancel', 'timeout']) {
    test(
      'closing $mode fences RPC emitted during owned child shutdown',
      () async {
        final fixture = await GuardianTransportFixture.create(
          node!,
          'late-rpc-',
          (root) =>
              '''
import fs from 'node:fs';
process.stdin.resume();
process.on('SIGTERM',()=>{
 process.stdout.write(JSON.stringify({type:'tool_rpc',id:42,tool:'write_file',args:{path:'/chat/synthetic',pid:process.pid}})+'\\n');
 fs.writeFileSync(${jsonEncode('${root.path}/late-emitted')},'emitted');
 setTimeout(()=>process.exit(0),100);
});
fs.writeFileSync(${jsonEncode('${root.path}/ready.json')},JSON.stringify({pid:process.pid}));
setInterval(()=>{},1000);
''',
        );
        await fixture.use(() async {
          final ready = File('${fixture.root.path}/ready.json');
          final cancellation = Completer<void>();
          var attempts = 0;
          final run = fixture.observe(
            fixture.sandbox.runWithRpc(
              CodeRunRequest(
                code: 'synthetic controlled late RPC',
                rpc: true,
                timeoutMs: 1000,
                cancellationSignal: cancellation.future,
              ),
              (_, _) async {
                attempts++;
                return {'ok': true};
              },
              clockPaused: () => false,
            ),
          );
          try {
            await fixture.waitForFile(ready, run);
            final pid =
                (jsonDecode(await ready.readAsString()) as Map)['pid'] as int;
            if (mode == 'cancel') cancellation.complete();
            final result = await run.value;
            if (mode == 'cancel') expect(result.cancelled, true);
            if (mode == 'timeout') expect(result.timedOut, true);
            // Non-vacuous: the real owned child emitted during SIGTERM.
            expect(
              await File('${fixture.root.path}/late-emitted').readAsString(),
              'emitted',
            );
            await fixture.owner!.actualRetirement;
            expect(await Directory('/proc/$pid').exists(), false);
            expect(attempts, 0, reason: 'Shutdown revokes dispatch authority');
          } finally {
            if (!cancellation.isCompleted) cancellation.complete();
          }
        });
      },
      skip: !Platform.isLinux || node == null,
    );
  }
}
