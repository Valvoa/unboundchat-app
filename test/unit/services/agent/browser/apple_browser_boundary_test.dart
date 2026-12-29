// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/apple_browser_boundary.dart';

void main() {
  test('WebKit URL rules block private addresses and local names', () {
    const cases = <String, bool>{
      'http://127.0.0.1/': true,
      'http://127.1/': true,
      'http://0/': true,
      'http://0.0.0.0/': true,
      'http://10.0.0.1/': true,
      'http://10.255.255.255:8080/a': true,
      'http://169.254.1.2/': true,
      'http://172.16.0.1/': true,
      'http://172.31.255.255/': true,
      'http://192.168.0.1/': true,
      'http://100.64.0.1/': true,
      'http://100.127.255.254/': true,
      'http://224.0.0.1/': true,
      'http://239.255.255.255/': true,
      'http://255.255.255.255/': true,
      'http://2130706433/': true,
      'http://0x7f000001/': true,
      'http://017700000001/': true,
      'http://0177.0.0.1/': true,
      'http://0x7f.0x0.0x0.0x1/': true,
      'http://127.0x0.0.1/': true,
      'http://evil.com@127.0.0.1/': true,
      'http://evil.com@localhost:8080/': true,
      'https://LOCALHOST./': true,
      'http://x.localhost/': true,
      'http://printer.local/': true,
      'https://NAS.INTERNAL/': true,
      'https://router.home.arpa/': true,
      'http://[::1]/': true,
      'http://[::]/': true,
      'http://[::ffff:127.0.0.1]/': true,
      'http://[fc00::1]/': true,
      'http://[fd12::2]/': true,
      'http://[fe80::1]:80/': true,
      'http://[ff02::1]/': true,
      'file:///private/etc/hosts': true,
      'ftp://example.com/a': true,
      'wss://example.com/socket': true,
      'blob:https://example.com/id': true,
      'javascript:alert(1)': true,
      'about:config': true,
      'httpx://example.com/': true,
      'https://8.8.8.8/': false,
      'http://11.0.0.1/': false,
      'http://172.15.0.1/': false,
      'http://172.32.0.1/': false,
      'http://100.63.0.1/': false,
      'http://100.128.0.1/': false,
      'http://100.0.0.1/': false,
      'http://223.255.255.255/': false,
      'http://example.com/': false,
      'http://localhost.evil.com/': false,
      'http://printer.local.evil.com/': false,
      'http://[2001:4860:4860::8888]/': false,
      'http://[2606:4700::1111]/': false,
      'about:blank': false,
      'data:text/html,hello': false,
    };
    expect(cases.length, greaterThanOrEqualTo(40));
    for (final entry in cases.entries) {
      expect(
        AppleBrowserBoundary.blocksUrl(entry.key),
        entry.value,
        reason: entry.key,
      );
    }
  });

  test('every native blocker uses the mirrored WebKit regex subset', () {
    expect(
      AppleBrowserBoundary.contentBlockers.length,
      AppleBrowserBoundary.urlFilters.length,
    );
    for (var i = 0; i < AppleBrowserBoundary.urlFilters.length; i++) {
      final filter = AppleBrowserBoundary.urlFilters[i];
      expect(filter, isNot(contains('|')));
      expect(filter, isNot(contains('(?')));
      expect(filter, isNot(contains('\\1')));
      expect(AppleBrowserBoundary.contentBlockers[i].trigger.urlFilter, filter);
    }
  });
}
