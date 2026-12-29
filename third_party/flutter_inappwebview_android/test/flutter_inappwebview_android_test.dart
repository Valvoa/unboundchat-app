import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Upstream 1.1.3 shipped this file empty. This pins the original disposal
// patch. Desktop bridge hardening has separate behavior tests beside this file.
const _manager = 'android/src/main/java/com/pichillilorenzo/'
    'flutter_inappwebview_android/webview/InAppWebViewManager.java';

void main() {
  test('dispose() skips the null left by disposeKeepAlive()', () {
    final source = File(_manager).readAsStringSync();
    final start = source.indexOf('public void dispose()');
    expect(start, isNonNegative);
    final dispose = source.substring(start, source.indexOf('\n  }\n', start));
    final guard = dispose.indexOf('if (flutterWebView == null)');
    expect(guard, isNonNegative);
    expect(dispose.indexOf('flutterWebView.keepAliveId'), greaterThan(guard));
  });
}
