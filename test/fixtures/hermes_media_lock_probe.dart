// SPDX-License-Identifier: MIT
import 'dart:io';

import 'lock_probe_failure.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    exitCode = 64;
    return;
  }
  final handle = await acquireOrExplain(File(args.single));
  if (handle == null) {
    stdout.writeln('BLOCKED');
    exitCode = 2;
    return;
  }
  try {
    stdout.writeln('OWNED');
    await stdin.first;
  } finally {
    await handle.close();
  }
}
