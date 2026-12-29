// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test(
    'full history and inventory export no filesystem path fragments',
    () async {
      final directory = await Directory.systemTemp.createTemp('export_paths_');
      addTearDown(() => directory.delete(recursive: true));
      final active = File('${directory.path}/app_logs.txt');
      const paths = [
        '/home/privateperson/privatefolder/privatefile.txt',
        '/Users/privateperson/Library/privatefolder/privatefile.txt',
        r'C:\Users\privateperson\privatefolder\privatefile.txt',
        r'D:\privatefolder\privatefile.txt',
        r'\\privateserver\privatefolder\privatefile.txt',
        '/data/user/0/app/privatefolder/privatefile.txt',
        '/tmp/privatefolder/privatefile.txt',
        './privatefolder/privatefile.txt',
        '../privatefolder/privatefile.txt',
        'privatefolder/privatefile.txt',
        'privatefolder/čudnaprivatefile.txt',
        'čudnaprivatefolder/privatefile.txt',
        'čudnaprivatefolder/',
        'privatefolder/',
        r'privatefolder\privatefile.txt',
        'file:///home/privateperson/privatefolder/privatefile.txt',
        'package:unboundchat/privatefolder/privatefile.dart:12:3',
      ];
      final history = StringBuffer();
      for (final path in paths) {
        history.writeln(
          '[2026-10-29 12:00:00.000+01:00] ERROR   '
          '[SYNC] event=sync.pull.failed count=7 path=$path',
        );
      }
      history.writeln(
        "  Error: denied '/home/privateperson/private folder/privatefile.txt'",
      );
      history.writeln(
        '  Stack: #0 safeSymbol (/tmp/privatefolder/privatefile.dart:12:3)',
      );
      history.writeln("  Error: denied 'private folder/privatefile.txt'");
      await active.writeAsString(history.toString());
      await File('${active.path}.1').writeAsString(history.toString());
      final logger = AppLogger.forTesting(logFile: active);

      final exported = await logger.getLogContent();
      final inventory = await logger.describeLogSources();

      for (final fragment in [
        'privateperson',
        'privatefolder',
        'private folder',
        'privatefile',
        'čudnaprivatefolder',
        'čudnaprivatefile',
        'privateserver',
        directory.path,
      ]) {
        expect(exported, isNot(contains(fragment)), reason: fragment);
        expect(inventory, isNot(contains(fragment)), reason: fragment);
      }
      expect(exported, contains('[PATH_REDACTED]'));
      expect(exported, contains('safeSymbol'));
      expect(exported, contains('count=7'));
      expect(inventory, contains('generation .1:'));
      expect(inventory, contains('active:'));
      expect(inventory, contains('bytes, modified'));
      expect(inventory, isNot(contains('directory:')));
    },
  );
}
