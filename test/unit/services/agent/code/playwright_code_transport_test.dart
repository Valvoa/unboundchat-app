// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';

import '../../../../helpers/guardian_transport_fixture.dart';

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final available = Platform.isLinux && node != null;
  test(
    'cancelled RPC never writes a late result to its retired native child',
    () async {
      final fixture = await GuardianTransportFixture.create(
        node!,
        'rpc-retirement-',
        (_) =>
            "process.stdin.once('data',()=>process.stdout.write(JSON.stringify({type:'tool_rpc',id:1,tool:'read_file',args:{pid:process.pid}})+'\\n'));setInterval(()=>{},1000);",
      );
      await fixture.use(() async {
        final cancel = Completer<void>();
        final pending = Completer<Map<String, Object?>>();
        final started = Completer<int>();
        final late = _LateResult();
        final run = fixture.observe(
          fixture.sandbox.runWithRpc(
            CodeRunRequest(
              code: 'synthetic local transport only',
              rpc: true,
              cancellationSignal: cancel.future,
            ),
            (_, args) {
              started.complete(args['pid'] as int);
              return pending.future;
            },
            clockPaused: () => false,
          ),
        );
        try {
          // Propagate early original failure rather than stranding this barrier.
          final pid = await Future.any<int>([
            started.future,
            run.value.then<int>((_) => throw StateError('RPC did not start')),
          ]);
          cancel.complete();
          await fixture.owner!.actualRetirement;
          expect(await Directory('/proc/$pid').exists(), false);
          expect(
            run.settled,
            false,
            reason: 'Admitted RPC is still owned after native retirement',
          );
          pending.complete({'content': late});
          final result = await run.value;
          expect(result.ok, false);
          expect(result.cancelled, true);
          expect(late.serializations, 0);
        } finally {
          if (!cancel.isCompleted) cancel.complete();
          if (!pending.isCompleted) pending.complete({'content': late});
        }
      });
    },
    skip: !available,
  );
  test(
    'split UTF8 and coalesced RPC frames preserve exact arguments',
    () async {
      final fixture = await GuardianTransportFixture.create(
        node!,
        'rpc-framing-',
        (_) => r"""
import {createInterface} from 'node:readline';
let replies=0;
createInterface({input:process.stdin}).on('line', line => {
 const input=JSON.parse(line);
 if(input.type==='tool_rpc_result') {
  if(++replies===2) process.stdout.write(JSON.stringify({ok:true,result:'verified',console:[],output_files:[],elapsed_ms:0,timed_out:false})+'\n');
  return;
 }
 const first=Buffer.from(JSON.stringify({type:'tool_rpc',id:1,tool:'read_file',args:{path:'漢🙂'}})+'\n');
 const second=JSON.stringify({type:'tool_rpc',id:2,tool:'read_file',args:{path:'second'}})+'\n';
 const boundary=first.indexOf(Buffer.from('漢'))+1;
 process.stdout.write(first.subarray(0,boundary));
 setTimeout(()=>process.stdout.write(Buffer.concat([first.subarray(boundary),Buffer.from(second)])),10);
});
""",
      );
      await fixture.use(() async {
        final paths = <String>[];
        final run = fixture.observe(
          fixture.sandbox.runWithRpc(
            CodeRunRequest(code: 'synthetic framing', rpc: true),
            (_, args) async {
              paths.add(args['path'] as String);
              return {'content': args['path']};
            },
            clockPaused: () => false,
          ),
        );
        final result = await run.value;
        expect(result.ok, true, reason: result.error.toString());
        expect(result.result, 'verified');
        expect(paths, ['漢🙂', 'second']);
        await fixture.owner!.actualRetirement;
      });
    },
    skip: !available,
  );

  test(
    'active RPC response failure remains a truthful sandbox failure',
    () async {
      final fixture = await GuardianTransportFixture.create(
        node!,
        'rpc-active-failure-',
        (_) =>
            "process.stdin.once('data',()=>process.stdout.write(JSON.stringify({type:'tool_rpc',id:1,tool:'read_file',args:{pid:process.pid}})+'\\n'));setInterval(()=>{},1000);",
      );
      await fixture.use(() async {
        var pid = 0;
        final run = fixture.observe(
          fixture.sandbox.runWithRpc(
            CodeRunRequest(code: 'synthetic invalid response', rpc: true),
            (_, args) async {
              pid = args['pid'] as int;
              return {'content': Object()};
            },
            clockPaused: () => false,
          ),
        );
        final result = await run.value;
        expect(result.ok, false);
        expect(result.cancelled, false);
        expect(result.timedOut, false);
        expect(result.error?['name'], 'SandboxError');
        expect(pid, greaterThan(0));
        await fixture.owner!.actualRetirement;
        expect(await Directory('/proc/$pid').exists(), false);
      });
    },
    skip: !available,
  );

  for (final script in <String, String>{
    'malformed': "process.stdout.write('not-json\\n');",
    'invalid RPC':
        "process.stdout.write(JSON.stringify({type:'tool_rpc',id:'wrong',tool:'read_file',args:{}})+'\\n');",
    'oversized': "process.stdout.write('x'.repeat(16*1024*1024+1));",
  }.entries) {
    test('transport refuses ${script.key} without dispatch', () async {
      final fixture = await GuardianTransportFixture.create(
        node!,
        'rpc-refusal-',
        (_) =>
            "process.stdin.once('data',()=>{${script.value}});setInterval(()=>{},1000);",
      );
      await fixture.use(() async {
        var calls = 0;
        final run = fixture.observe(
          fixture.sandbox.runWithRpc(
            CodeRunRequest(code: 'synthetic refusal', rpc: true),
            (_, args) async {
              calls++;
              return {};
            },
            clockPaused: () => false,
          ),
        );
        if (script.key == 'invalid RPC') {
          final result = await run.value;
          expect(result.ok, false);
          expect(result.timedOut, false);
          expect(result.error?['name'], 'SandboxError');
        } else {
          await expectLater(
            run.value,
            throwsA(
              isA<CodeSandboxOwnershipException>()
                  .having(
                    (error) => error.stage,
                    'stage',
                    CodeSandboxOwnershipStage.output,
                  )
                  .having(
                    (error) => error.reason,
                    'reason',
                    script.key == 'malformed'
                        ? CodeSandboxOwnershipReason.invalidOutput
                        : CodeSandboxOwnershipReason.outputBound,
                  ),
            ),
          );
        }
        expect(calls, 0);
        await fixture.owner!.actualRetirement;
      });
    }, skip: !available);
  }
}

class _LateResult {
  int serializations = 0;
  String toJson() {
    serializations++;
    return 'synthetic local result';
  }
}
