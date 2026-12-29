// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/log_ref.dart';
import '../../features/chat/data/repositories/attachment_repository.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_queue_manager.dart';
import '../tools/public_image_loader.dart';

final generatedImageAttachmentServiceProvider =
    Provider<GeneratedImageAttachmentService>((ref) {
      return GeneratedImageAttachmentService(
        db: ref.watch(databaseProvider),
        attachmentRepository: ref.watch(attachmentRepositoryProvider),
        syncQueueManager: ref.watch(syncQueueManagerProvider),
      );
    });

/// Counts generated images saved as attachments and records failed image URLs.
class GeneratedImageExternalizationResult {
  const GeneratedImageExternalizationResult({
    required this.savedCount,
    required this.failedUrls,
    required this.createdAttachments,
    this.savedOrdinals = const [],
  });

  final int savedCount;
  final List<int> savedOrdinals;
  final List<String> failedUrls;
  final List<({int id, String filePath, bool fileCreated})> createdAttachments;
}

/// Converts assistant-generated image payloads into local attachments.
///
/// This keeps large base64 image bodies out of synced message rows. Attachment
/// bytes are still encrypted and uploaded by AttachmentSyncService.
class GeneratedImageAttachmentService {
  GeneratedImageAttachmentService({
    required AppDatabase db,
    required AttachmentRepository attachmentRepository,
    SyncQueueManager? syncQueueManager,
    FutureOr<void> Function(int messageId)? beforeMigrationCas,
    PublicImageLoader? imageLoader,
  }) : _db = db,
       _attachmentRepository = attachmentRepository,
       _syncQueueManager = syncQueueManager,
       _beforeMigrationCas = beforeMigrationCas,
       _imageLoader = imageLoader ?? PublicImageLoader();

  final AppDatabase _db;
  final AttachmentRepository _attachmentRepository;
  final SyncQueueManager? _syncQueueManager;
  final FutureOr<void> Function(int messageId)? _beforeMigrationCas;
  final PublicImageLoader _imageLoader;

  static final RegExp _dataImageRegex = RegExp(
    r'data:image/([a-zA-Z0-9.+-]+);base64,([A-Za-z0-9+/=\r\n]+)',
  );

  static final RegExp _markdownImageRegex = RegExp(
    r'!\[[^\]]*\]\((data:image/[^\s\)]+)\)',
  );

  Future<GeneratedImageExternalizationResult> saveGeneratedImages({
    required int messageId,
    required List<String> imageUrls,
  }) async {
    var saved = 0;
    final savedOrdinals = <int>[];
    final failed = <String>[];
    final created = <({int id, String filePath, bool fileCreated})>[];

    for (var i = 0; i < imageUrls.length; i++) {
      final imageUrl = imageUrls[i];
      try {
        final image = await _loadImageBytes(imageUrl);
        final attachment = await _saveAttachment(
          messageId: messageId,
          bytes: image.bytes,
          mimeType: image.mimeType,
          ordinal: i + 1,
        );
        if (attachment != null) created.add(attachment);
        saved++;
        savedOrdinals.add(i + 1);
      } catch (e) {
        failed.add(imageUrl);
        AppLogger.instance.event(
          LogEvents.chatGeneratedImageExternalizeDegraded,
          fields: {
            'messageId': LogValue.ref(LogRef.rowId(messageId)),
            'ordinal': LogValue.count(i + 1),
            ...asyncFailureFields(
              e,
              source: 'generated_image_attachment',
              operation: 'externalize',
              category: 'chat',
            ),
          },
          error: e,
        );
      }
    }

    AppLogger.instance.event(
      LogEvents.chatStreamingMessageReconciliationOk,
      fields: {
        'phase': LogValue.token('generated_images'),
        'messageId': LogValue.ref(LogRef.rowId(messageId)),
        'savedCount': LogValue.count(saved),
        'failedCount': LogValue.count(failed.length),
      },
    );
    return GeneratedImageExternalizationResult(
      savedCount: saved,
      savedOrdinals: savedOrdinals,
      failedUrls: failed,
      createdAttachments: created,
    );
  }

  /// Migrates a bounded batch of historical assistant messages that still
  /// contain inline base64 image data.
  Future<int> migrateEmbeddedGeneratedImages({int limit = 100}) async {
    final messages =
        await (_db.select(_db.messages)
              ..where((t) => t.role.equalsValue(MessageRole.assistant))
              ..where((t) => t.isDeleted.equals(false))
              ..where((t) => t.content.like('%data:image/%'))
              ..limit(limit))
            .get();

    var migrated = 0;
    for (final message in messages) {
      final imageUrls = extractEmbeddedDataImageUrls(message.content);
      if (imageUrls.isEmpty) continue;

      final result = await saveGeneratedImages(
        messageId: message.id,
        imageUrls: imageUrls,
      );
      if (result.savedCount == 0) continue;
      await _beforeMigrationCas?.call(message.id);

      final cleaned = stripEmbeddedDataImages(
        message.content,
        savedOrdinals: result.savedOrdinals.toSet(),
      );
      final replacement = cleaned.trim().isEmpty
          ? '[Image attached]'
          : cleaned.trim();

      int updated;
      try {
        updated = await _db.transaction(() async {
          final count =
              await (_db.update(_db.messages)
                    ..where((t) => t.id.equals(message.id))
                    ..where(
                      (t) => t.localRevision.equals(message.localRevision),
                    ))
                  .write(
                    MessagesCompanion(
                      content: Value(replacement),
                      pendingSync: const Value(true),
                      localRevision: Value(message.localRevision + 1),
                    ),
                  );
          if (count != 1) return count;
          if (_syncQueueManager != null) {
            await _syncQueueManager.enqueueMessage(
              messageId: message.id,
              syncId: message.syncId,
              operation: message.syncId != null
                  ? SyncOperation.update
                  : SyncOperation.create,
            );
          }
          return count;
        });
      } catch (_) {
        await _rollbackCreatedAttachments(result.createdAttachments);
        rethrow;
      }
      if (updated == 0) {
        await _rollbackCreatedAttachments(result.createdAttachments);
        continue;
      }

      migrated++;
    }

    if (migrated > 0) {
      AppLogger.instance.event(
        LogEvents.chatGeneratedImageMigrationOk,
        fields: {'messageCount': LogValue.count(migrated)},
      );
    }

    return migrated;
  }

  List<String> extractEmbeddedDataImageUrls(String content) {
    return _dataImageRegex
        .allMatches(content)
        .map((match) => match.group(0))
        .whereType<String>()
        .toList(growable: false);
  }

  String stripEmbeddedDataImages(String content, {Set<int>? savedOrdinals}) {
    var ordinal = 0;
    // One pass avoids stripping the payload inside a failed markdown image.
    final occurrences = RegExp(
      '${_markdownImageRegex.pattern}|${_dataImageRegex.pattern}',
    );
    return content
        .replaceAllMapped(occurrences, (match) {
          ordinal++;
          return savedOrdinals == null || savedOrdinals.contains(ordinal)
              ? ''
              : match.group(0)!;
        })
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  Future<PublicImageData> _loadImageBytes(String imageUrl) {
    return _imageLoader.load(imageUrl);
  }

  Future<({int id, String filePath, bool fileCreated})?> _saveAttachment({
    required int messageId,
    required Uint8List bytes,
    required String mimeType,
    required int ordinal,
  }) async {
    final digest = sha256.convert(bytes).toString();
    final extension = _extensionForMimeType(mimeType);
    final fileName =
        'generated-image-$ordinal-${digest.substring(0, 12)}'
        '.$extension';
    final dir = await AppDirectories.getAttachmentsDirectory(
      identity: _db.localDataIdentity,
    );
    final filePath = p.join(dir.path, '$messageId-$fileName');
    final existing =
        await (_db.select(_db.attachments)
              ..where((t) => t.messageId.equals(messageId))
              ..where((t) => t.filePath.equals(filePath)))
            .getSingleOrNull();
    final file = File(filePath);
    final fileExisted = await file.exists();
    final validExisting =
        fileExisted &&
        await file.length() == bytes.length &&
        listEquals(await file.readAsBytes(), bytes);
    if (fileExisted && !validExisting) {
      AppLogger.instance.event(
        LogEvents.chatGeneratedImageExternalizeDegraded,
        fields: {
          'phase': LogValue.token('existing_file_repair'),
          'messageId': LogValue.ref(LogRef.rowId(messageId)),
          'ordinal': LogValue.count(ordinal),
          'errorRuntimeType': LogValue.errorType(
            StateError('Image bytes mismatch'),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.attachmentCopyIntegrityMismatch,
          ),
        },
      );
    }
    // A repaired preexisting path is not ours to delete on CAS rollback.
    final fileCreated = !fileExisted;
    Directory? staging;
    try {
      if (!validExisting) {
        staging = await Directory(dir.path).createTemp('.generated-image-');
        final temporary = File(p.join(staging.path, 'image'));
        await temporary.writeAsBytes(bytes, flush: true);
        await temporary.rename(filePath);
      }
      if (existing != null) return null;
      final attachment = await _db.transaction(() async {
        final owner = await (_db.select(
          _db.messages,
        )..where((t) => t.id.equals(messageId))).getSingleOrNull();
        final conversation = owner == null
            ? null
            : await (_db.select(_db.conversations)
                    ..where((t) => t.id.equals(owner.conversationId)))
                  .getSingleOrNull();
        if (owner == null ||
            owner.isDeleted ||
            conversation == null ||
            conversation.isDeleted) {
          throw StateError('Generated image owner was deleted');
        }
        return _attachmentRepository.createAttachment(
          messageId: messageId,
          filePath: filePath,
          fileName: fileName,
          type: AttachmentType.image,
          fileSize: bytes.length,
          mimeType: mimeType,
        );
      });
      return (id: attachment.id, filePath: filePath, fileCreated: fileCreated);
    } catch (_) {
      if (fileCreated && await file.exists()) await file.delete();
      rethrow;
    } finally {
      if (staging != null) await staging.delete(recursive: true);
    }
  }

  Future<void> _rollbackCreatedAttachments(
    List<({int id, String filePath, bool fileCreated})> attachments,
  ) async {
    if (attachments.isEmpty) return;
    await (_db.delete(
      _db.attachments,
    )..where((t) => t.id.isIn(attachments.map((item) => item.id)))).go();
    for (final attachment in attachments.where((item) => item.fileCreated)) {
      final file = File(attachment.filePath);
      try {
        if (await file.exists()) await file.delete();
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.chatGeneratedImageRollbackDegraded,
          fields: {'errorRuntimeType': LogValue.errorType(error)},
          error: error,
        );
      }
    }
  }

  String _extensionForMimeType(String mimeType) {
    switch (mimeType.toLowerCase()) {
      case 'image/jpeg':
      case 'image/jpg':
        return 'jpg';
      case 'image/webp':
        return 'webp';
      case 'image/gif':
        return 'gif';
      case 'image/svg+xml':
        return 'svg';
      case 'image/png':
      default:
        return 'png';
    }
  }
}
