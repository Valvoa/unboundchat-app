// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';

void main() {
  final chromium = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  test(
    'Chromium computes, reads, writes, captures and isolates',
    () async {
      final root = Directory.current.path;
      final sandbox = PlaywrightCodeSandbox(
        paths: PlaywrightCodePaths(
          node: node!,
          helper: '$root/linux/browser/sandbox.mjs',
          chromium: chromium!,
        ),
      );
      final result = await sandbox.run(
        CodeRunRequest(
          code: '''
      console.log('started');
      const rows=(await ub.readText('data.csv')).trim().split('\\n');
      ub.writeFile('sum.txt', String(Number(rows[1].split(',')[1])+Number(rows[2].split(',')[1])));
      ub.writeFile('plot.bin', new Uint8Array([0,255]));
      return {count: rows.length-1};
    ''',
          inputs: [
            CodeInputFile(
              name: 'data.csv',
              mimeType: 'text/csv',
              data: Uint8List.fromList('name,value\na,2\nb,3\n'.codeUnits),
            ),
          ],
        ),
      );
      expect(result.ok, true, reason: result.error.toString());
      expect(result.result, {'count': 2});
      expect(result.console.single['text'], 'started');
      expect(result.outputFiles[0].data, '5'.codeUnits);
      expect(result.outputFiles[1].data, [0, 255]);
      final error = await sandbox.run(
        CodeRunRequest(code: 'throw new TypeError("bad");'),
      );
      expect(error.ok, false);
      expect(error.error?['name'], 'TypeError');
      expect(error.error?['line'], isA<int>());
      final timeout = await sandbox.run(
        CodeRunRequest(code: 'while(true){}', timeoutMs: 1000),
      );
      expect(timeout.timedOut, true);
      final cancelled = await sandbox.run(
        CodeRunRequest(
          code: 'while(true){}',
          cancellationSignal: Future<void>.delayed(
            const Duration(milliseconds: 300),
          ),
        ),
      );
      expect(cancelled.cancelled, true);
      final next = await sandbox.run(CodeRunRequest(code: 'return 42;'));
      expect(next.result, 42);
      final first = await sandbox.run(
        CodeRunRequest(
          code: '''
      try { localStorage.setItem('secret','yes'); } catch (error) {}
      try { indexedDB.open('secret'); } catch (error) {}
      return true;
    ''',
        ),
      );
      expect(first.ok, true);
      final second = await sandbox.run(
        CodeRunRequest(
          code: '''
      let storage = null;
      try { storage = localStorage.getItem('secret'); } catch (error) {}
      let databases = [];
      try { databases = (await indexedDB.databases()).map(db => db.name); } catch (error) {}
      return {storage, database: databases.includes('secret')};
    ''',
        ),
      );
      expect(second.result, {'storage': null, 'database': false});
    },
    skip: chromium == null || node == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Chromium blocks every network API without a loopback request',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var hits = 0;
      final subscription = server.listen((request) async {
        hits++;
        request.response.write('unexpected');
        await request.response.close();
      });
      try {
        final root = Directory.current.path;
        final sandbox = PlaywrightCodeSandbox(
          // This checks network policy, not renderer startup latency. Use the
          // existing RPC work clock seam while retaining real Chromium/I/O.
          rpcElapsedTime: () => Duration.zero,
          paths: PlaywrightCodePaths(
            node: node!,
            helper: '$root/linux/browser/sandbox.mjs',
            chromium: chromium!,
          ),
        );
        final url = 'http://127.0.0.1:${server.port}/';
        final run = await sandbox.runWithRpc(
          CodeRunRequest(
            rpc: true,
            code:
                '''
        const url = '$url'; const blocked=[];
        try { await fetch(url); blocked.push(false); } catch(error) { blocked.push(true); }
        try { const x=new XMLHttpRequest(); x.open('GET',url); await new Promise((resolve,reject)=>{x.onload=resolve;x.onerror=reject;x.send();}); blocked.push(false); } catch(error) { blocked.push(true); }
        try { const w=new WebSocket(url.replace('http:','ws:')); await new Promise((resolve,reject)=>{w.onopen=resolve;w.onerror=reject;}); blocked.push(false); } catch(error) { blocked.push(true); }
        const img=document.createElement('img');
        const imageBlocked=new Promise(resolve=>{img.onload=()=>resolve(false);img.onerror=()=>resolve(true);});
        img.src=url; document.body.append(img);
        blocked.push(await imageBlocked);
        blocked.push(navigator.sendBeacon(url,'x')===false);
        try { await import(url); blocked.push(false); } catch(error) { blocked.push(true); }
        return blocked;
      ''',
          ),
          (_, _) async => throw StateError('Unexpected network-policy RPC'),
          clockPaused: () => false,
        );
        expect(run.ok, true, reason: run.error.toString());
        expect(run.result, [true, true, true, true, true, true]);
        expect(hits, 0);
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    },
    skip: chromium == null || node == null,
  );
}
