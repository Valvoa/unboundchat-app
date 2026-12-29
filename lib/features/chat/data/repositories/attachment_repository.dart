// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show listEquals;
import '../../../../core/errors/exceptions.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../../../../services/logging/log_events.dart';
import '../conversation_store_watch.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/file/file_picker_service.dart' as picker;

final attachmentRepositoryProvider = Provider<AttachmentRepository>((ref) {
  final database = ref.watch(databaseProvider);
  return AttachmentRepository(database);
});

/// CRUD repository for the `Attachments` table.
///
/// Owns attachment rows (image / file references) bound to chat messages
/// via [messageId]. Pure-Drift operations only — sync queueing for
/// attachments lives in [AttachmentSyncOrchestrator], and binary upload /
/// download happens in [AttachmentSyncService].
///
/// Use the [attachmentRepositoryProvider] to consume; do not construct
/// directly so tests can override.
class AttachmentRepository {
  final AppDatabase _db;
  final _attachmentListeners = <int, Set<StreamController<List<Attachment>>>>{};
  final _attachmentSnapshots = <int, List<Attachment>>{};
  StreamSubscription<List<Attachment>>? _attachmentWatch;
  Timer? _attachmentWatchRestart;

  AttachmentRepository(this._db);

  /// Copy a replacement before changing the existing row. Its message and
  /// sync identities stay in place even if the copy or transaction fails.
  Future<Attachment> replaceAttachmentFile({
    required int attachmentId,
    required picker.PickedAttachment replacement,
    required Future<String> Function(picker.PickedAttachment, int)
    copyToStorage,
  }) async {
    final existing = await (_db.select(
      _db.attachments,
    )..where((row) => row.id.equals(attachmentId))).getSingleOrNull();
    if (existing == null) throw StateError('Attachment no longer exists');
    final replacementType = replacement.isImage
        ? AttachmentType.image
        : AttachmentType.document;
    if (replacement.type == picker.AttachmentType.audio ||
        existing.type != replacementType) {
      throw ArgumentError.value(replacement.type, 'replacement.type');
    }

    final copiedPath = await copyToStorage(replacement, existing.messageId);
    try {
      return await _db.transaction(() async {
        final current = await (_db.select(
          _db.attachments,
        )..where((row) => row.id.equals(attachmentId))).getSingleOrNull();
        if (current == null || current.messageId != existing.messageId) {
          throw StateError('Attachment changed while replacing file');
        }
        await (_db.update(
          _db.attachments,
        )..where((row) => row.id.equals(attachmentId))).write(
          AttachmentsCompanion(
            filePath: Value(copiedPath),
            fileName: Value(replacement.name),
            fileSize: Value(replacement.size),
            mimeType: Value(replacement.mimeType),
            thumbnailPath: const Value(null),
          ),
        );
        return (_db.select(
          _db.attachments,
        )..where((row) => row.id.equals(attachmentId))).getSingle();
      });
    } catch (error) {
      // A failed transaction must not leave the new private copy behind.
      final copy = File(copiedPath);
      if (await copy.exists()) await copy.delete();
      rethrow;
    }
  }

  /// Create a new attachment
  Future<Attachment> createAttachment({
    required int messageId,
    required String filePath,
    required String fileName,
    required AttachmentType type,
    required int fileSize,
    String? mimeType,
    String? thumbnailPath,
  }) async {
    final id = await _db
        .into(_db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: messageId,
            filePath: filePath,
            fileName: fileName,
            type: type,
            fileSize: fileSize,
            mimeType: Value(mimeType),
            thumbnailPath: Value(thumbnailPath),
          ),
        );

    return Attachment(
      id: id,
      messageId: messageId,
      filePath: filePath,
      fileName: fileName,
      type: type,
      fileSize: fileSize,
      mimeType: mimeType,
      thumbnailPath: thumbnailPath,
    );
  }

  /// Get all attachments for a message
  Future<List<Attachment>> getAttachmentsForMessage(int messageId) async {
    return (_db.select(
      _db.attachments,
    )..where((a) => a.messageId.equals(messageId))).get();
  }

  /// Look up the exact attachment row named by a history failure.
  Future<Attachment?> getAttachmentById(int id) => (_db.select(
    _db.attachments,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  /// Retained transcript metadata shares one table watch and one batch read.
  /// Each row still receives only its own changes, retaining stable geometry
  /// when it is lazily unmounted and revisited.
  Stream<List<Attachment>> watchAttachments(int messageId) {
    late StreamController<List<Attachment>> controller;
    controller = StreamController<List<Attachment>>(
      onListen: () {
        final listeners = _attachmentListeners.putIfAbsent(messageId, () => {});
        final added = listeners.isEmpty;
        listeners.add(controller);
        final cached = _attachmentSnapshots[messageId];
        if (cached != null) controller.add(cached);
        if (added) _scheduleAttachmentWatch();
      },
      onCancel: () {
        final listeners = _attachmentListeners[messageId]!;
        listeners.remove(controller);
        if (listeners.isEmpty) {
          _attachmentListeners.remove(messageId);
          _attachmentSnapshots.remove(messageId);
          _scheduleAttachmentWatch();
        }
      },
    );
    return controller.stream;
  }

  void _scheduleAttachmentWatch() {
    // Row construction/disposal comes in bursts. Reconfigure once per turn,
    // preserving cached snapshots throughout a loaded-window change.
    _attachmentWatchRestart ??= Timer(Duration.zero, () {
      _attachmentWatchRestart = null;
      final previous = _attachmentWatch;
      _attachmentWatch = null;
      if (previous != null) unawaited(previous.cancel());
      if (_attachmentListeners.isEmpty) return;
      _startAttachmentWatch();
    });
  }

  void _startAttachmentWatch() {
    final query = _db.select(_db.attachments)
      // Integer constants avoid SQLite's platform-dependent bind-variable limit
      // for long loaded histories; Drift still owns SQL serialization.
      ..where(
        (a) => a.messageId.isInExp([
          for (final id in _attachmentListeners.keys) Constant(id),
        ]),
      );
    _attachmentWatch =
        watchConversationStore(
          _db,
          TableUpdateQuery.onTable(_db.attachments),
          query.get,
          equivalent: listEquals,
          failureEvent: LogEvents.chatAttachmentReadFailed,
          failureCode: AppErrorCode.asyncReadFailed,
          workKind: UiWorkKind.transcriptQuery,
        ).listen(
          (rows) {
            final byMessage = <int, List<Attachment>>{};
            for (final row in rows) {
              (byMessage[row.messageId] ??= []).add(row);
            }
            for (final entry in _attachmentListeners.entries) {
              final current = byMessage[entry.key] ?? const <Attachment>[];
              if (listEquals(_attachmentSnapshots[entry.key], current)) {
                continue;
              }
              final snapshot = current.isEmpty
                  ? const <Attachment>[]
                  : List<Attachment>.unmodifiable(current);
              _attachmentSnapshots[entry.key] = snapshot;
              for (final listener in entry.value) {
                listener.add(snapshot);
              }
            }
          },
          // log-hygiene: ignore watchConversationStore logs chatAttachmentReadFailed before forwarding.
          onError: (Object error, StackTrace stack) {
            // watchConversationStore owns structured failure diagnostics. Forward
            // the same error to every row, then permit an equal recovery snapshot.
            _attachmentSnapshots.clear();
            for (final listeners in _attachmentListeners.values) {
              for (final listener in listeners) {
                listener.addError(error, stack);
              }
            }
          },
        );
  }

  /// Get all attachments for a conversation (by joining with messages)
  Future<List<Attachment>> getAttachmentsForConversation(
    int conversationId,
  ) async {
    final query = _db.select(_db.attachments).join([
      innerJoin(
        _db.messages,
        _db.messages.id.equalsExp(_db.attachments.messageId),
      ),
    ])..where(_db.messages.conversationId.equals(conversationId));

    final results = await query.get();
    return results.map((row) => row.readTable(_db.attachments)).toList();
  }

  /// Get all image attachments for a conversation
  Future<List<Attachment>> getImagesForConversation(int conversationId) async {
    final all = await getAttachmentsForConversation(conversationId);
    return all.where((a) => a.type == AttachmentType.image).toList();
  }

  /// Delete an attachment
  Future<void> deleteAttachment(int id) async {
    final attachment = await (_db.select(
      _db.attachments,
    )..where((a) => a.id.equals(id))).getSingleOrNull();
    if (attachment == null) return;

    await _deleteFiles(attachment);
    await (_db.delete(_db.attachments)..where((a) => a.id.equals(id))).go();
  }

  /// Delete all attachments for a message
  Future<void> deleteAttachmentsForMessage(int messageId) async {
    final attachments = await (_db.select(
      _db.attachments,
    )..where((a) => a.messageId.equals(messageId))).get();
    for (final attachment in attachments) {
      await _deleteFiles(attachment);
    }
    await (_db.delete(
      _db.attachments,
    )..where((a) => a.messageId.equals(messageId))).go();
  }

  Future<void> _deleteFiles(Attachment attachment) async {
    final paths = <String>{attachment.filePath};
    final thumbnailPath = attachment.thumbnailPath;
    if (thumbnailPath != null) paths.add(thumbnailPath);
    for (final filePath in paths) {
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
    }
  }
}
