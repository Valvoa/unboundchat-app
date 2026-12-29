// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../services/hermes/hermes_media_android_export_provider.dart';
import 'hermes_media_android_export_port.dart';

/// Presentation sees the media port, not a platform channel or URI.
final hermesAndroidMediaExportProvider =
    Provider<AsyncValue<HermesMediaAndroidExportPort?>>(
      (ref) => ref.watch(hermesNativeMediaExportProvider),
    );
