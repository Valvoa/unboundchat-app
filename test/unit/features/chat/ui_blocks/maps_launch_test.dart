// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/place/place.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/maps_launch.dart';

void main() {
  const point = UiPlace(name: 'Café & Bar', lat: 28.47, lng: -16.25);
  const address = UiPlace(name: 'Café', address: 'Calle A & B, Santa Cruz');
  test('Android uses the documented navigation URI and encoded geo query', () {
    final route = placeMapUris(
      point,
      platform: TargetPlatform.android,
      route: true,
    );
    expect(route.first.toString(), 'google.navigation:q=28.47%2C-16.25');
    final map = placeMapUris(point, platform: TargetPlatform.android).first;
    expect(map.scheme, 'geo');
    expect(map.path, '28.47,-16.25');
    expect(map.queryParameters['q'], '28.47,-16.25(Café & Bar)');
    expect(
      Uri.parse(map.toString()).queryParameters['q'],
      map.queryParameters['q'],
    );
  });
  test('iOS uses native maps and Apple directions as fallback', () {
    final routes = placeMapUris(
      point,
      platform: TargetPlatform.iOS,
      route: true,
    );
    expect(routes.first.scheme, 'maps');
    expect(routes.first.queryParameters['daddr'], '28.47,-16.25');
    expect(routes.last.host, 'maps.apple.com');
    expect(routes.last.queryParameters['daddr'], '28.47,-16.25');
    expect(
      placeMapUris(
        point,
        platform: TargetPlatform.iOS,
      ).first.queryParameters['ll'],
      '28.47,-16.25',
    );
  });
  for (final platform in [
    TargetPlatform.windows,
    TargetPlatform.linux,
    TargetPlatform.macOS,
    TargetPlatform.fuchsia,
  ]) {
    test('$platform opens browser directions and map search', () {
      final routes = placeMapUris(address, platform: platform, route: true);
      expect(routes, hasLength(1));
      expect(routes.single.host, 'www.google.com');
      expect(routes.single.path, '/maps/dir/');
      expect(routes.single.queryParameters['destination'], address.address);
      expect(
        placeMapUris(point, platform: platform).single.path,
        '/maps/search/',
      );
    });
  }
  test(
    'address destinations work on mobile; web never tries custom schemes',
    () {
      for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
        final route = placeMapUris(
          address,
          platform: platform,
          route: true,
        ).first;
        expect(route.toString(), contains('Calle'));
        expect(
          placeMapUris(point, platform: platform, web: true).single.scheme,
          'https',
        );
      }
    },
  );
  test('a name-only place still has a Map action, but no route', () {
    const place = UiPlace(name: 'Plaza de España');
    expect(
      placeMapUris(
        place,
        platform: TargetPlatform.linux,
      ).single.queryParameters['query'],
      place.name,
    );
    expect(
      placeMapUris(place, platform: TargetPlatform.android, route: true),
      isEmpty,
    );
  });
  test(
    'native refusal and plugin exception both try web; success stops',
    () async {
      for (final outcome in ['refused', 'throws', 'ok']) {
        final calls = <Uri>[];
        final result = await launchPlaceMap(
          point,
          platform: TargetPlatform.android,
          launcher: (uri) async {
            calls.add(uri);
            if (uri.scheme == 'geo') {
              if (outcome == 'throws') {
                throw PlatformException(code: 'unavailable');
              }
              return outcome == 'ok';
            }
            return true;
          },
        );
        expect(result, isTrue);
        expect(calls, hasLength(outcome == 'ok' ? 1 : 2));
        if (outcome != 'ok') expect(calls.last.scheme, 'https');
      }
    },
  );
  test('final refusal is reported and timeouts stay unknown', () async {
    expect(
      await launchPlaceMap(
        point,
        platform: TargetPlatform.android,
        launcher: (_) async => false,
      ),
      isFalse,
    );
    final calls = <Uri>[];
    await expectLater(
      launchPlaceMap(
        point,
        platform: TargetPlatform.android,
        launcher: (uri) async {
          calls.add(uri);
          throw TimeoutException('unknown');
        },
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(calls, hasLength(1));
  });
}
