// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'live_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('per-key native adapter retains independent durable records', () async {
    final parent = Directory('build/cross-stack-hosted')
      ..createSync(recursive: true);
    final root = parent.createTempSync('adapter-');
    addTearDown(() => root.deleteSync(recursive: true));
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    installFileStorage(root.path, separateRecords: true);
    for (final key in ['binding-a.state', 'binding-b.state']) {
      await channel.invokeMethod<void>('write', {'key': key, 'value': key});
    }
    expect(root.listSync().whereType<File>(), hasLength(2));
    installFileStorage(root.path, separateRecords: true);
    await channel.invokeMethod<void>('write', {
      'key': 'binding-a.state',
      'value': 'reopened',
    });
    expect(
      await channel.invokeMethod<String>('read', {'key': 'binding-a.state'}),
      'reopened',
    );
    expect(
      await channel.invokeMethod<String>('read', {'key': 'binding-b.state'}),
      'binding-b.state',
    );
    expect(
      await channel.invokeMethod<String>('read', {'key': 'missing'}),
      isNull,
    );
  });
}
