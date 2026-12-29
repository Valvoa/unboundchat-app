// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/ui_blocks/event_calendar_handoff.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/event/event.dart';
import 'package:unboundchat/features/workspace/data/file_preview_actions.dart';
import 'package:unboundchat/services/export/export_service.dart';

class _CacheAdapter implements ExportPlatformAdapter {
  _CacheAdapter(this.cache);
  final Directory cache;
  @override
  bool get usesSaveDialog => false;
  @override
  Future<Directory> cacheDirectory(LocalDataIdentity identity) async => cache;
  @override
  Future<void> shareFile({required File file, required String subject}) =>
      throw StateError('calendar_must_declare_mime_and_origin');
  @override
  Future<String?> saveFile({
    required Uint8List bytes,
    required String fileName,
    required String extension,
  }) => throw UnimplementedError();
}

class _CalendarActions extends FilePreviewActions {
  _CalendarActions(super.ref);
  String? sharedType;
  @override
  Future<void> share({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required Rect origin,
  }) async {
    expect(name, 'event.ics');
    expect(String.fromCharCodes(bytes), contains('BEGIN:VCALENDAR\r\n'));
    sharedType = mimeType;
  }
}

void main() {
  test(
    'calendar handoff declares text/calendar through attachment sharing',
    () async {
      final cache = await Directory.systemTemp.createTemp('mime-test-');
      addTearDown(() => cache.delete(recursive: true));
      late _CalendarActions actions;
      final container = ProviderContainer(
        overrides: [
          exportPlatformAdapterProvider.overrideWithValue(_CacheAdapter(cache)),
          filePreviewActionsProvider.overrideWith(
            (ref) => actions = _CalendarActions(ref),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(eventCalendarHandoffProvider)
          .share(
            const UiEventBlock(
              title: 'Walk',
              start: '2026-10-20T10:00:00+01:00',
            ),
          );
      expect(actions.sharedType, 'text/calendar');
    },
  );
}
