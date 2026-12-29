// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'remote_blob_store.dart';

/// Legacy blob store backed by the Supabase Storage `sync-attachments` bucket.
///
/// This remains as a fallback while existing users' encrypted blobs are copied
/// to S3-compatible object storage. New production uploads use the presigned
/// S3 blob store.
class SupabaseStorageBlobStore implements RemoteBlobStore {
  SupabaseStorageBlobStore(
    this._supabase, {
    String bucketName = 'sync-attachments',
  }) : _bucketName = bucketName;

  final SupabaseClient _supabase;
  final String _bucketName;
  bool _bucketVerified = false;

  @override
  Future<bool> ensureAvailable() async {
    if (_bucketVerified) return true;

    try {
      await _supabase.storage
          .from(_bucketName)
          .list(path: '', searchOptions: const SearchOptions(limit: 1));
      _bucketVerified = true;
      return true;
    } catch (e) {
      final errorStr = e.toString();
      if (errorStr.contains('Bucket not found') || errorStr.contains('404')) {
        AppLogger.instance.event(
          LogEvents.syncBlobStoreDegraded,
          fields: {
            'store': LogValue.token('legacy_supabase'),
            'reason': LogValue.token('unavailable'),
          },
        );
        return false;
      }
      throw RemoteBlobStoreException(
        'Legacy attachment bucket availability check failed',
        e,
      );
    }
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) async {
    await _supabase.storage
        .from(_bucketName)
        .uploadBinary(
          key,
          bytes,
          fileOptions: FileOptions(upsert: true, contentType: contentType),
        );
  }

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    try {
      return await _supabase.storage.from(_bucketName).download(key);
    } catch (error) {
      throw RemoteBlobStoreException.fromDownloadError(error);
    }
  }

  @override
  Future<void> deleteObjects(List<String> keys) async {
    if (keys.isEmpty) return;
    await _supabase.storage.from(_bucketName).remove(keys);
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) async {
    final keys = <String>[];

    Future<void> visit(String currentPrefix) async {
      const pageSize = 100;
      var offset = 0;
      while (true) {
        final entries = await _supabase.storage
            .from(_bucketName)
            .list(
              path: currentPrefix,
              searchOptions: SearchOptions(limit: pageSize, offset: offset),
            );

        for (final entry in entries) {
          final childPath = currentPrefix.isEmpty
              ? entry.name
              : '$currentPrefix/${entry.name}';
          if (entry.id != null) {
            keys.add(childPath);
          } else {
            await visit(childPath);
          }
        }

        if (entries.length < pageSize) break;
        offset += entries.length;
      }
    }

    await visit(prefix.replaceFirst(RegExp(r'/+$'), ''));
    return keys;
  }
}
