// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/browser_host_resolution.dart';

void main() {
  group('isBlockedBrowserAddress', () {
    test('blocks loopback, private, link-local, and CGN IPv4 ranges', () {
      const blocked = [
        '127.0.0.1',
        '10.1.2.3',
        '172.16.0.9',
        '192.168.200.10',
        '169.254.1.1',
        '100.64.0.1',
        '0.0.0.0',
        '224.0.0.1',
      ];
      for (final host in blocked) {
        expect(
          isBlockedBrowserAddress(InternetAddress(host)),
          isTrue,
          reason: host,
        );
      }
    });

    test('blocks IPv4-mapped IPv6 wrappers around blocked ranges', () {
      expect(
        isBlockedBrowserAddress(InternetAddress('::ffff:127.0.0.1')),
        isTrue,
      );
      expect(
        isBlockedBrowserAddress(InternetAddress('::ffff:192.168.1.1')),
        isTrue,
      );
      expect(
        isBlockedBrowserAddress(InternetAddress('::ffff:93.184.216.34')),
        isFalse,
      );
    });

    test('blocks IPv6 loopback, unspecified, and unique-local', () {
      for (final host in ['::1', '::', 'fc00::1', 'fd12:3456::1', 'fe80::1']) {
        expect(
          isBlockedBrowserAddress(InternetAddress(host)),
          isTrue,
          reason: host,
        );
      }
      expect(
        isBlockedBrowserAddress(InternetAddress('2606:2800:220:1::1')),
        isFalse,
      );
    });

    test('allows public IPv4', () {
      expect(
        isBlockedBrowserAddress(InternetAddress('93.184.216.34')),
        isFalse,
      );
      expect(isBlockedBrowserAddress(InternetAddress('8.8.8.8')), isFalse);
    });
  });

  group('browserHostResolvesToBlockedAddress', () {
    test('checks IP literals without a lookup', () async {
      var lookedUp = false;
      final blocked = await browserHostResolvesToBlockedAddress(
        '127.0.0.1',
        lookup: (host) async {
          lookedUp = true;
          return const [];
        },
      );
      expect(blocked, isTrue);
      expect(lookedUp, isFalse);
    });

    test('blocks hostnames resolving to any private address', () async {
      final blocked = await browserHostResolvesToBlockedAddress(
        'internal.example.com',
        lookup: (host) async => [
          InternetAddress('93.184.216.34'),
          InternetAddress('10.0.0.5'),
        ],
      );
      expect(blocked, isTrue);
    });

    test('allows hostnames resolving publicly', () async {
      final blocked = await browserHostResolvesToBlockedAddress(
        'example.com',
        lookup: (host) async => [InternetAddress('93.184.216.34')],
      );
      expect(blocked, isFalse);
    });

    test('treats lookup failure as unresolved rather than blocked', () async {
      final blocked = await browserHostResolvesToBlockedAddress(
        'nonexistent.invalid',
        lookup: (host) async => throw const SocketException('lookup failed'),
      );
      expect(blocked, isFalse);
    });
  });

  group('resolvePublicBrowserHost', () {
    test('fails closed for alternate loopback spellings', () async {
      for (final host in ['127.1', '2130706433', '0177.0.0.1', '0x7f000001']) {
        await expectLater(
          resolvePublicBrowserHost(
            host,
            lookup: (_) async => [InternetAddress.loopbackIPv4],
          ),
          throwsA(isA<BrowserHostResolutionException>()),
          reason: host,
        );
      }
    });

    test('fails closed when any DNS answer is private', () async {
      await expectLater(
        resolvePublicBrowserHost(
          'rebind.example',
          lookup: (_) async => [
            InternetAddress('93.184.216.34'),
            InternetAddress('169.254.169.254'),
          ],
        ),
        throwsA(isA<BrowserHostResolutionException>()),
      );
    });

    test('fails closed on empty and failed DNS answers', () async {
      await expectLater(
        resolvePublicBrowserHost('empty.example', lookup: (_) async => []),
        throwsA(isA<BrowserHostResolutionException>()),
      );
      await expectLater(
        resolvePublicBrowserHost(
          'failed.example',
          lookup: (_) async => throw const SocketException('lookup failed'),
        ),
        throwsA(isA<BrowserHostResolutionException>()),
      );
    });

    test('returns the exact validated public DNS answers', () async {
      final expected = [
        InternetAddress('93.184.216.34'),
        InternetAddress('8.8.8.8'),
      ];

      final resolved = await resolvePublicBrowserHost(
        'public.example',
        lookup: (_) async => expected,
      );

      expect(
        resolved.map((address) => address.address),
        expected.map((address) => address.address),
      );
      expect(
        () => resolved.add(InternetAddress.loopbackIPv4),
        throwsUnsupportedError,
      );
    });
  });
}
