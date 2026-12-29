// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/core/storage/owned_file_lock.dart';

import 'lock_probe_failure.dart';

// Synthetic process fixture. Only lock acquisition and lifetime are observable.
//
// `probe`/`hold`: acquire the lock at args[1] once. `serve`: stay alive and
// answer one lock path per stdin line (see [_serve]).
Future<void> main(List<String> args) async {
  if (args[0] == 'serve') {
    await _serve();
    return;
  }
  final owner = await acquireOrExplain(File(args[1]));
  if (owner == null) {
    exitCode = 73;
    return;
  }
  try {
    stdout.writeln('owned');
    if (args[0] == 'hold') await stdin.first;
  } finally {
    await owner.close();
  }
}

/// Long-lived probe: pays the VM cold start once. Prints `ready`, then for
/// each stdin line (a lock path) tries to acquire it, releases it at once, and
/// replies with one line: `73` when another owner holds it, `0` when it was
/// free, or `error:<type>` when acquisition or release threw. A failure never
/// ends the server, so the caller always gets a reply. EOF on stdin ends it.
Future<void> _serve() async {
  stdout.writeln('ready');
  await stdout.flush();
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final path in lines) {
    String reply;
    try {
      final owner = await OwnedFileLock.tryAcquire(File(path));
      if (owner == null) {
        reply = '73';
      } else {
        await owner.close();
        reply = '0';
      }
    } catch (error) {
      reply = 'error:${error.runtimeType}';
    }
    stdout.writeln(reply);
    await stdout.flush();
  }
}
