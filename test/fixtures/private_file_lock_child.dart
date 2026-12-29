// SPDX-License-Identifier: MIT
import 'dart:io';

import 'lock_probe_failure.dart';

// Synthetic process-lock fixture; never accepts or prints application content.
Future<void> main(List<String> args) async {
  final handle = await acquireOrExplain(File(args[1]));
  if (handle == null) {
    exitCode = 73;
    return;
  }
  stdout.writeln('owned');
  if (args[0] == 'hold') await stdin.first;
  await handle.close();
}
