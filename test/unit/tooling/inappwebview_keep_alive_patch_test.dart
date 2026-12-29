// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _package = 'third_party/flutter_inappwebview_android';
const _manager =
    '$_package/android/src/main/java/com/pichillilorenzo/'
    'flutter_inappwebview_android/webview/InAppWebViewManager.java';

String _method(String source, String signature) {
  final start = source.indexOf(signature);
  expect(start, isNonNegative, reason: 'missing $signature');
  final end = source.indexOf('\n  }\n', start);
  expect(end, greaterThan(start));
  return source.substring(start, end);
}

void main() {
  // Phone finding B30: disposeKeepAlive() leaves a null map value, and the
  // unpatched dispose() dereferenced it during MainActivity.onDestroy.
  test('keep-alive disposal leaves the null value the dispose loop skips', () {
    final source = File(_manager).readAsStringSync();
    expect(
      _method(source, 'public void disposeKeepAlive('),
      contains('keepAliveWebViews.put(keepAliveId, null);'),
      reason:
          'If upstream stops storing null, re-check whether the patch '
          'is still needed before removing it.',
    );
    final dispose = _method(source, 'public void dispose()');
    final loop = dispose.indexOf('for (FlutterWebView flutterWebView');
    final guard = dispose.indexOf('if (flutterWebView == null)');
    final read = dispose.indexOf('flutterWebView.keepAliveId');
    expect(loop, isNonNegative);
    expect(guard, greaterThan(loop));
    expect(read, greaterThan(guard), reason: 'null check must precede use');
  });

  test('the app resolves the patched copy, not the hosted 1.1.3', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(
      pubspec,
      contains(
        '  flutter_inappwebview_android:\n'
        '    path: $_package\n',
      ),
    );
    final lock = File('pubspec.lock').readAsStringSync();
    final entry = lock.substring(
      lock.indexOf('  flutter_inappwebview_android:'),
      lock.indexOf('  flutter_inappwebview_internal_annotations:'),
    );
    expect(entry, contains('path: "$_package"'));
    expect(entry, contains('version: "1.1.3"'));
  });
}
