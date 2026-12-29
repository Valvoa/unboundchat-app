// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';

import '../../../../helpers/guardian_transport_fixture.dart';

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final available = Platform.isLinux && node != null;
  for (final mode in [
    'cancel',
    'timeout',
    'invalid_stdout',
    'rpc_cancel',
    'rpc_timeout',
    'rpc_paused',
  ]) {
    test('initial unread native input is bounded by $mode', () async {
      // Local guardian transport contract, not Chromium or device execution.
      final fixture = await GuardianTransportFixture.create(
        node!,
        'input-deadline-',
        (root) =>
            '''
import fs from 'node:fs';
fs.writeFileSync(${jsonEncode('${root.path}/pid.json')}, JSON.stringify({pid:process.pid}));
let invalid=false;
let released=false;
setInterval(()=>{
 ${mode == 'invalid_stdout' ? "if(!invalid && fs.existsSync(${jsonEncode('${root.path}/invalid-output')})) {invalid=true;process.stdout.write('invalid-json\\n');}" : ''}
 if(!released && fs.existsSync(${jsonEncode('${root.path}/release')})) {
  released=true;
  process.stdin.resume();
 }
},10);
''',
      );
      await fixture.use(() async {
        final pidFile = File('${fixture.root.path}/pid.json');
        final release = File('${fixture.root.path}/release');
        final cancellation = Completer<void>();
        final rpc = mode.startsWith('rpc_');
        var approvalPending = false;
        final request = CodeRunRequest(
          code: 'synthetic local pipe backpressure only',
          inputs: [
            CodeInputFile(
              name: 'synthetic.bin',
              mimeType: 'application/octet-stream',
              data: Uint8List(4 * 1024 * 1024),
            ),
          ],
          timeoutMs: 1000,
          rpc: rpc,
          cancellationSignal: cancellation.future,
        );
        final sandbox = fixture.sandbox;
        final run = fixture.observe(
          rpc
              ? sandbox.runWithRpc(
                  request,
                  (_, _) async => {},
                  clockPaused: () => approvalPending,
                )
              : sandbox.run(request),
        );
        int? pid;
        try {
          await fixture.waitForFile(pidFile, run);
          pid = (jsonDecode(await pidFile.readAsString()) as Map)['pid'] as int;
          expect(await Directory('/proc/$pid').exists(), true);
          if (mode == 'invalid_stdout') {
            // Capture the live owner/helper before malformed output can retire it.
            // Stdin stays unread while that output settles initial delivery.
            expect(run.settled, false);
            await File(
              '${fixture.root.path}/invalid-output',
            ).writeAsString('release');
          }
          if (mode == 'cancel' || mode == 'rpc_cancel') cancellation.complete();
          if (mode == 'rpc_paused') {
            final original = fixture.owner!;
            await original.pause();
            expect(original.isPaused, true);
            approvalPending = true;
            await Future<void>.delayed(const Duration(milliseconds: 1500));
            expect(
              run.settled,
              false,
              reason: 'Verified kernel pause refunds approval time',
            );
            expect(original.isPaused, true);
            expect(await Directory('/proc/$pid').exists(), true);
            approvalPending = false;
            await original.resume();
            expect(original.isPaused, false);
          }
          await Future<void>.delayed(const Duration(seconds: 3));
          expect(
            run.settled,
            true,
            reason: 'Stop/deadline covers unread initial input',
          );
          if (mode == 'invalid_stdout') {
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
                      CodeSandboxOwnershipReason.invalidOutput,
                    ),
              ),
            );
          } else {
            final result = await run.value;
            expect(result.ok, false);
            if (mode == 'cancel' || mode == 'rpc_cancel') {
              expect(result.cancelled, true);
            } else {
              expect(result.timedOut, true);
            }
          }
          await fixture.owner!.actualRetirement;
          expect(await Directory('/proc/$pid').exists(), false);
        } finally {
          // Release only this owned read gate; the fixture joins the original run.
          await release.writeAsString('release');
          approvalPending = false;
          if (!cancellation.isCompleted) cancellation.complete();
        }
      });
    }, skip: !available);
  }
  test('early RPC reply waits for the same initial input writer', () async {
    final fixture = await GuardianTransportFixture.create(
      node!,
      'input-rpc-order-',
      (root) =>
          '''
import fs from 'node:fs';
import {createInterface} from 'node:readline';
process.stdout.write(JSON.stringify({type:'tool_rpc',id:7,tool:'read_file',args:{pid:process.pid}})+'\\n');
let attached=false;
let initial=false;
setInterval(()=>{
 if(attached || !fs.existsSync(${jsonEncode('${root.path}/release')})) return;
 attached=true;
 createInterface({input:process.stdin}).on('line',line=>{
  const payload=JSON.parse(line);
  if(payload.type==='tool_rpc_result') {
   const valid=initial && payload.id===7 && payload.result.content==='synthetic reply';
   process.stdout.write(JSON.stringify({ok:valid,result:{initial_seen:initial,reply_after_initial:valid,pid:process.pid},console:[],output_files:[],elapsed_ms:0,timed_out:false})+'\\n');
  } else {
   initial=payload.id===1 && payload.inputs[0].bytes===4194304;
   fs.writeFileSync(${jsonEncode('${root.path}/initial-seen')},'seen');
  }
 });
},10);
''',
    );
    await fixture.use(() async {
      final release = File('${fixture.root.path}/release');
      final initialSeen = File('${fixture.root.path}/initial-seen');
      final cancellation = Completer<void>();
      var calls = 0;
      final run = fixture.observe(
        fixture.sandbox.runWithRpc(
          CodeRunRequest(
            code: 'synthetic early RPC',
            rpc: true,
            timeoutMs: 5000,
            cancellationSignal: cancellation.future,
            inputs: [
              CodeInputFile(
                name: 'synthetic.bin',
                mimeType: 'application/octet-stream',
                data: Uint8List(4 * 1024 * 1024),
              ),
            ],
          ),
          (_, args) async {
            calls++;
            expect(
              await initialSeen.exists(),
              false,
              reason: 'RPC precedes actual child input consumption',
            );
            await release.writeAsString('release');
            return {'content': 'synthetic reply'};
          },
          clockPaused: () => false,
        ),
      );
      try {
        final result = await run.value;
        expect(result.ok, true, reason: result.error.toString());
        expect(calls, 1);
        final proof = result.result as Map;
        expect(proof['initial_seen'], true);
        expect(proof['reply_after_initial'], true);
        await fixture.owner!.actualRetirement;
        expect(await Directory('/proc/${proof['pid']}').exists(), false);
      } finally {
        await release.writeAsString('release');
        if (!cancellation.isCompleted) cancellation.complete();
      }
    });
  }, skip: !available);
}
