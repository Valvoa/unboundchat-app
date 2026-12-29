// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../domain/ui_blocks/types/place/place.dart';

/// Native destinations first, then a browser destination. Never reads location.
List<Uri> placeMapUris(
  UiPlace place, {
  required TargetPlatform platform,
  bool route = false,
  bool web = false,
}) {
  if (route && !place.hasDestination) return const [];
  final coordinates = place.hasCoordinates ? '${place.lat},${place.lng}' : null;
  final destination = coordinates ?? place.address ?? place.name;
  final fallback = route
      ? Uri.https('www.google.com', '/maps/dir/', {
          'api': '1',
          'destination': destination,
        })
      : Uri.https('www.google.com', '/maps/search/', {
          'api': '1',
          'query': destination,
        });
  if (web) return [fallback];
  if (platform == TargetPlatform.android) {
    return [
      route
          ? Uri.parse('google.navigation:q=${Uri.encodeComponent(destination)}')
          : Uri(
              scheme: 'geo',
              path: coordinates ?? '0,0',
              queryParameters: {
                'q': coordinates == null
                    ? destination
                    : '$coordinates(${place.name})',
              },
            ),
      fallback,
    ];
  }
  if (platform == TargetPlatform.iOS) {
    return [
      Uri(
        scheme: 'maps',
        host: '',
        queryParameters: route
            ? {'daddr': destination}
            : {
                'q': coordinates == null ? destination : place.name,
                'll': ?coordinates,
              },
      ),
      route
          ? Uri.https('maps.apple.com', '/', {'daddr': destination})
          : fallback,
    ];
  }
  return [fallback];
}

Future<bool> _launch(Uri uri, Future<bool> Function(Uri) launch) => bounded(
  launch(uri),
  within: InteractionBudgets.provider,
  onTimeout: LogEvents.chatMessageLinkOpenDegraded,
);

/// A refused or unavailable native app falls back to the web. A timeout stays
/// unknown: opening another app then could cause two late launches.
Future<bool> launchPlaceMap(
  UiPlace place, {
  required TargetPlatform platform,
  bool route = false,
  bool web = false,
  Future<bool> Function(Uri)? launcher,
}) async {
  final uris = placeMapUris(place, platform: platform, route: route, web: web);
  final launch =
      launcher ?? (uri) => launchUrl(uri, mode: LaunchMode.externalApplication);
  if (uris.isEmpty) return false;
  if (uris.length == 1) return _launch(uris.single, launch);
  try {
    if (await _launch(uris.first, launch)) return true;
  } catch (error) {
    if (error is TimeoutException) rethrow;
    // bounded reports the native error; the browser attempt still gets a result.
    return _launch(uris.last, launch);
  }
  return _launch(uris.last, launch);
}

/// Telephone destinations are restricted to dial characters by the parser.
Future<bool> launchPlacePhone(UiPlace place) => place.phone == null
    ? Future.value(false)
    : _launch(
        Uri(
          scheme: 'tel',
          path: place.phone!.replaceAll(RegExp(r'[^+0-9]'), ''),
        ),
        (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
      );
