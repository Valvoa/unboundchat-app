// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/export/export_service.dart';
import '../../../workspace/data/file_preview_actions.dart';
import '../../domain/ui_blocks/ics_writer.dart';
import '../../domain/ui_blocks/types/event/event.dart';

/// Reuses private export staging and attachment sharing with a calendar MIME.
final eventCalendarHandoffProvider = Provider<EventCalendarHandoff>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final platform = ref.watch(exportPlatformAdapterProvider);
  final actions = ref.watch(filePreviewActionsProvider);
  bool current() =>
      ref.mounted &&
      access == LocalDataPartitionAccess.ready &&
      ref.read(localDataIdentityProvider) == identity &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;
  return EventCalendarHandoff(
    cacheDirectory: () => platform.cacheDirectory(identity),
    shareFile: (file, origin) async {
      final bytes = await actions.readLocal(file.path);
      if (!current()) throw StateError('calendar_partition_unavailable');
      await actions.share(
        bytes: bytes,
        name: 'event.ics',
        mimeType: 'text/calendar',
        origin: origin,
      );
    },
    isCurrent: current,
  );
});

/// One unique staging folder prevents overlapping shares from overwriting data.
class EventCalendarHandoff {
  const EventCalendarHandoff({
    required this.cacheDirectory,
    required this.shareFile,
    required this.isCurrent,
  });
  final Future<Directory> Function() cacheDirectory;
  final Future<void> Function(File, Rect) shareFile;
  final bool Function() isCurrent;

  Future<void> share(UiEventBlock event, {Rect origin = Rect.zero}) async {
    if (!isCurrent()) throw StateError('calendar_partition_unavailable');
    final cache = await cacheDirectory();
    if (!isCurrent()) throw StateError('calendar_partition_unavailable');
    final directory = await cache.createTemp('calendar-');
    try {
      final file = File(p.join(directory.path, 'event.ics'));
      await file.writeAsString(writeUiEventIcs(event), flush: true);
      if (!isCurrent()) throw StateError('calendar_partition_unavailable');
      await shareFile(file, origin);
    } finally {
      // The attachment helper joins the share sheet before retiring our copy.
      await directory.delete(recursive: true);
    }
  }
}
