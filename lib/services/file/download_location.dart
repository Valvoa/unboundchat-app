// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/local_data/local_data_identity.dart';

/// Device authority: this key is deliberately absent from sync/backup payloads.
const downloadLocationPreferenceKey = 'download_location_v1';

enum DownloadMode { defaultFolder, custom, ask }

/// Device-local download choice, normalized to the current platform authority.
@immutable
class DownloadLocation {
  const DownloadLocation({
    this.customPath,
    this.androidTreeUri,
    this.askEveryTime = false,
  });

  final String? customPath;
  final String? androidTreeUri;
  final bool askEveryTime;

  DownloadMode get mode => askEveryTime
      ? DownloadMode.ask
      : customPath == null && androidTreeUri == null
      ? DownloadMode.defaultFolder
      : DownloadMode.custom;

  String get modeToken => switch (mode) {
    DownloadMode.defaultFolder => 'default',
    DownloadMode.custom => 'custom',
    DownloadMode.ask => 'ask',
  };

  DownloadLocation forPlatform(TargetPlatform platform) => switch (platform) {
    TargetPlatform.android => DownloadLocation(
      androidTreeUri: androidTreeUri,
      askEveryTime: askEveryTime,
    ),
    TargetPlatform.iOS => const DownloadLocation(askEveryTime: true),
    TargetPlatform.macOS => DownloadLocation(askEveryTime: askEveryTime),
    _ => DownloadLocation(customPath: customPath, askEveryTime: askEveryTime),
  };

  String encode() => jsonEncode({
    'customPath': customPath,
    'androidTreeUri': androidTreeUri,
    'askEveryTime': askEveryTime,
  });

  static DownloadLocation decode(String? value) {
    if (value == null) return const DownloadLocation();
    final json = jsonDecode(value) as Map<String, dynamic>;
    return DownloadLocation(
      customPath: json['customPath'] as String?,
      androidTreeUri: json['androidTreeUri'] as String?,
      askEveryTime: json['askEveryTime'] as bool,
    );
  }
}

/// A captured identity is used even when authentication changes during I/O.
Future<DownloadLocation> readDownloadLocation(
  LocalDataIdentity identity,
) async {
  final preferences = await LocalDataPreferences.getInstance(identity);
  await preferences.reload();
  return DownloadLocation.decode(
    preferences.getString(downloadLocationPreferenceKey),
  );
}
