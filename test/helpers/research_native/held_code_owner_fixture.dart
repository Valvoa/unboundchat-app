// SPDX-License-Identifier: MIT
/// Scripted trusted pipe for join tests. It supplies no native kernel evidence.
const heldCodeOwnerFixtureScript = r'''
import {readFileSync, writeFileSync, existsSync} from 'node:fs';
const nonce = process.argv[3];
const birth = readFileSync(`/proc/${process.pid}/stat`, 'utf8')
  .split(') ')[1].split(' ')[19];
const emit = value => process.stdout.write(JSON.stringify(value) + '\n');
emit({channel:'owner',event:'ready',receipt:{nonce,
  unit:`unboundchat-code-${nonce}.service`,guardianPid:process.pid,
  guardianBirth:birth,directoryFd:1,mainPid:process.pid,mainBirth:birth,
  invocation:'a'.repeat(32),cgroup:'/scripted-only',dev:'1',ino:'1',
  wrapperPid:process.pid,wrapperBirth:birth,ledgerRevision:1,liveBirths:[]}});
writeFileSync(new URL('./started', import.meta.url), JSON.stringify({pid:process.pid,birth}));
process.stdin.resume();
process.stdin.once('end', () => {
  if (existsSync(new URL('./unknown-on-close', import.meta.url))) {
    emit({channel:'owner',event:'unknown',stage:'retireVerify',reason:'proofLost'});
  }
  const held = setInterval(() => {
    if (!existsSync(new URL('./release', import.meta.url))) return;
    clearInterval(held);
    emit({channel:'owner',event:'retired',unit:`unboundchat-code-${nonce}.service`});
  }, 10);
});
''';
