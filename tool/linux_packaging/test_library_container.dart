// SPDX-License-Identifier: MIT
// Explicit offline integration check; requires the installed Linux toolchain.
// Keep portable test discovery independent of Podman and its image storage.
import 'dart:io';

import '../build_linux.dart' show runLinuxLibraryCollection;

Future<void> main() async {
  final root = File.fromUri(Platform.script).parent.parent.parent;
  final scratch = Directory('${root.path}/build/test')
    ..createSync(recursive: true);
  final fixture = scratch.createTempSync('linux-library-container-');
  try {
    // Only this checkout is mounted. Its sibling models CI's RUNNER_TEMP,
    // while every host write remains within the test worktree.
    final checkout = Directory('${fixture.path}/checkout');
    final script = File(
      '${checkout.path}/tool/linux_packaging/collect_libraries.py',
    );
    script.parent.createSync(recursive: true);
    File(
      '${root.path}/tool/linux_packaging/collect_libraries.py',
    ).copySync(script.path);
    final bundle = Directory('${checkout.path}/build/bundle')
      ..createSync(recursive: true);
    for (final archive in [
      '${checkout.path}/build/linux-packages',
      '${fixture.path}/runner-temp/unboundchat-linux-41898870642-1',
    ]) {
      final pending = Directory(
        '$archive/v1.5.219/linux/.linux-package-fixture',
      )..createSync(recursive: true);
      final libraries = Directory('${pending.path}/appimage-libraries');
      await runLinuxLibraryCollection(
        podman: Platform.environment['PODMAN'] ?? 'podman',
        root: checkout.path,
        bundle: bundle.path,
        libraries: libraries.path,
        run: (command, args) async {
          final child = await Process.start(
            command,
            args,
            workingDirectory: checkout.path,
            mode: ProcessStartMode.inheritStdio,
          );
          final result = await child.exitCode;
          if (result != 0) {
            throw StateError(
              'Library container regression failed (exit $result).',
            );
          }
        },
      );
      if (!Directory('${libraries.path}/licenses').existsSync()) {
        throw StateError(
          'Container output did not reach the host staging directory.',
        );
      }
    }
    stdout.writeln('Library containers with local and external archives: PASS');
  } finally {
    fixture.deleteSync(recursive: true);
  }
}
