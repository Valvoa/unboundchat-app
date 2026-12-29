// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_link_opener.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> tap(String url) async {
    openMessageLink(url);
    await pumpEventQueue();
  }

  test('report Markdown links resolve within the current workspace mount', () {
    expect(
      resolveWorkspaceMessageLink('./research/report.md')?.display,
      '/chat/research/report.md',
    );
    expect(
      resolveWorkspaceMessageLink('/chat/research/report.md')?.display,
      '/chat/research/report.md',
    );
    expect(
      resolveWorkspaceMessageLink(
        'sources/source%20one.md#evidence',
        base: WorkspacePath.parse('/chat/research/report.md'),
      )?.display,
      '/chat/research/sources/source one.md',
    );
    expect(
      resolveWorkspaceMessageLink(
        '../other.md',
        base: WorkspacePath.parse('/chat/research/report.md'),
      )?.display,
      '/chat/other.md',
    );
    for (final name in [
      'source%23one.md',
      'source%3Fone.md',
      'source%2520one.md',
    ]) {
      expect(
        resolveWorkspaceMessageLink(name)?.name,
        Uri.decodeComponent(name),
      );
    }
    for (final invalid in [
      '../home/private.md',
      '%2e%2e/home/private.md',
      '//example.com/report.md',
      'file:///chat/report.md',
      'https://example.com/report.md',
      '/etc/passwd',
      'bad%2F..%2F..%2Fhome/private.md',
      '%5c..%5chome/private.md',
      'report.md?path=/home/private.md',
    ]) {
      expect(resolveWorkspaceMessageLink(invalid), isNull, reason: invalid);
    }
  });

  test('web and mail links reach the platform launcher', () async {
    for (final url in [
      'https://example.com/a',
      'http://example.com',
      'mailto:someone@example.com',
    ]) {
      calls.clear();
      await tap(url);
      expect(calls.map((c) => c.method), contains('launch'), reason: url);
    }
  });

  test('a link opens even when canLaunchUrl answers no', () async {
    // Android 11+ package visibility can hide every browser from
    // canLaunchUrl; the Links chips never asked, and inline links must not.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method != 'canLaunch';
        });
    await tap('https://example.com/a');
    expect(calls.map((c) => c.method), ['launch']);
    expect(
      calls.single.arguments,
      containsPair('url', 'https://example.com/a'),
    );
  });

  test('other schemes from message Markdown are never launched', () async {
    for (final url in [
      'intent://scan/#Intent;scheme=zxing;end',
      'file:///etc/passwd',
      'javascript:alert(1)',
      'someapp://do-something',
    ]) {
      await tap(url);
    }
    expect(calls, isEmpty);
  });
}
