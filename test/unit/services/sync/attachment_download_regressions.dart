// SPDX-License-Identifier: MIT
part of 'attachment_sync_service_test.dart';

class _DownloadGateBlobStore extends _TrackingBlobStore {
  _DownloadGateBlobStore(RemoteBlobStore delegate)
    : super(delegate, <String>[]);

  Object? failure;
  Uint8List? replacement;
  int reads = 0;
  int probes = 0;
  Object? listFailure;

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    reads++;
    final error = failure;
    if (error != null) throw error;
    return replacement ??
        await super.getObject(key, expectedSize: expectedSize);
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) async {
    probes++;
    final error = listFailure;
    if (error != null) throw error;
    return super.listObjectKeys(prefix: prefix);
  }
}

final class _DownloadDiagnosticProbe extends RemoteBlobStoreException {
  _DownloadDiagnosticProbe(this.errorCode, String reference)
    : super.typed(
        'Synthetic blob failure',
        action: RemoteBlobAction.get,
        subtype: RemoteBlobStoreFailureSubtype.getRateLimited,
        isRetriable: true,
        httpStatus: 429,
        sourceFailureRef: reference,
      );

  @override
  final String errorCode;

  @override
  get fields {
    final fields = super.fields;
    // AppLogger substitutes the resolved error code into the alias.
    return fields..['errorRuntimeType'] = fields['blobAction']!;
  }
}

void attachmentDownloadRegressions() {
  group('download retry policy', () {
    test(
      'fresh blob failure projects the complete analytics payload',
      () async {
        const codeProbe = 'synthetic_download_code_probe';
        const carryProbe = 'synthetic_download_reference_probe';
        const runId = 'lmnopqrst0';
        const validRef = 'a123456789';
        const event = 'sync.attachment_download.degraded';
        late _DownloadGateBlobStore primary;
        final sut = await _buildSut(
          now: () => DateTime.utc(2026, 12, 2),
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);

        final calls = <Map<String, dynamic>>[];
        final lines = <String>[];
        final logger = await _captureDownloadDiagnostics(sut, calls, lines);
        final runRef = SyncLog.runRef(runId).token;
        for (final (code, reference) in [
          (codeProbe, carryProbe),
          (AppErrorCode.attachmentDownloadRateLimited, validRef),
        ]) {
          final label = code == codeProbe ? 'sentinel' : 'recognized';
          await _seedRemoteAttachment(sut, syncId: 'diagnostic-$label');
          calls.clear();
          lines.clear();
          logger.clearEventTrailForTesting();
          primary.failure = _DownloadDiagnosticProbe(code, reference);
          final reads = primary.reads;
          final result = await sut.service.syncAttachments(
            allowUploads: false,
            runId: runId,
          );
          expect(result.degraded, isTrue);
          expect(primary.reads, reads + 1);
          final payloads = calls
              .where((row) => row['p_event'] == event)
              .toList();
          expect(payloads.length, 2);
          final local = lines.where((line) => line.contains('event=$event '));
          expect(local.length, 2);
          final expectedLocal = [
            'WARNING [SYNC] event=$event stage=download '
                'syncPhase=attachment_download blobAction=get '
                'store=primary_blob_download errorCode=$code httpStatus=429 '
                'runRef=$runRef sourceFailureRef=$reference socketFault=other '
                'failureSubtype=get_rate_limited retriable=true '
                'errorRuntimeType=get errorType=ApplicationError',
            'WARNING [SYNC] event=$event runRef=$runRef stage=download '
                'errorCode=$code retriable=true httpStatus=429 blobAction=get '
                'syncPhase=download sourceFailureRef=$reference '
                'socketFault=other failureSubtype=get_rate_limited '
                'errorRuntimeType=get '
                'errorType=ApplicationError',
          ];
          expect(
            local
                    .map((line) => line.substring(line.indexOf('] ') + 2))
                    .join('\n') ==
                expectedLocal.join('\n'),
            isTrue,
            reason: 'the local diagnostic line bodies retain their exact bytes',
          );
          final safe = code == codeProbe ? 'unknown' : code;
          final expectedFields = [
            {
              'stage': 'download',
              'syncPhase': 'attachment_download',
              'blobAction': 'get',
              'store': 'primary_blob_download',
              'errorCode': safe,
              'httpStatus': '429',
              'runRef': runRef,
              if (reference == validRef) 'sourceFailureRef': validRef,
              'socketFault': 'other',
              'failureSubtype': 'get_rate_limited',
              'retriable': 'true',
              'errorRuntimeType': safe,
            },
            {
              'runRef': runRef,
              'stage': 'download',
              'errorCode': safe,
              'retriable': 'true',
              'httpStatus': '429',
              'blobAction': 'get',
              'syncPhase': 'download',
              if (reference == validRef) 'sourceFailureRef': validRef,
              'socketFault': 'other',
              'failureSubtype': 'get_rate_limited',
              'errorRuntimeType': safe,
            },
          ];
          for (final (index, row) in payloads.indexed) {
            final serialized = jsonEncode(row);
            expect(
              !serialized.contains(codeProbe) &&
                  !serialized.contains(carryProbe),
              isTrue,
              reason: 'explicit code, substituted alias and carry must be safe',
            );
            expect(row['p_error_code'] == safe, isTrue);
            final fields = Map<String, dynamic>.from(row['p_fields'] as Map);
            expect(
              fields.keys.join(',') ==
                  [...expectedFields[index].keys, 'trail'].join(','),
              isTrue,
            );
            final trail = fields.remove('trail');
            expect(
              trail is String && trail.split('+').last == '$event-0',
              isTrue,
            );
            expect(
              jsonEncode(fields) == jsonEncode(expectedFields[index]),
              isTrue,
            );
          }
        }
      },
    );

    test(
      'held items have one safe receipt each on every restarted batch',
      () async {
        late _DownloadGateBlobStore primary;
        final sut = await _buildSut(
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'private-permanent');
        primary.replacement = Uint8List(3);
        await sut.service.syncAttachments(allowUploads: false);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final restarted = AttachmentSyncService(
          db: sut.db,
          encryption: sut.encryption,
          auth: sut.auth,
          supabase: sut.adapter,
          blobStore: primary,
          legacyBlobStore: primary,
        );
        for (var batch = 0; batch < 2; batch++) {
          lines.clear();
          await restarted.syncAttachments(allowUploads: false);
          final receipts = lines
              .where(
                (line) => line.contains('event=sync.attachment_hold.observed'),
              )
              .toList();
          expect(receipts, hasLength(1));
          expect(receipts.single, contains('holdKind=permanent'));
          expect(
            receipts.single,
            contains('errorCode=attachment_blob_truncated'),
          );
          expect(receipts.single, contains('fingerprintChanged=false'));
          expect(receipts.single, isNot(contains('private-permanent')));
        }
      },
    );

    test(
      'first app context releases an old hold once across restarts',
      () async {
        late _DownloadGateBlobStore primary;
        final sut = await _buildSut(
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'first-app-context');
        primary.replacement = Uint8List(3);
        await sut.service.syncAttachments(allowUploads: false);
        final cursor = (await sut.db.select(sut.db.syncState).get())
            .singleWhere((row) => row.lastSyncCursor != null);
        final state =
            jsonDecode(cursor.lastSyncCursor!) as Map<String, dynamic>;
        state.remove('appVersion');
        await (sut.db.update(
          sut.db.syncState,
        )..where((t) => t.id.equals(cursor.id))).write(
          SyncStateCompanion(lastSyncCursor: Value(jsonEncode(state))),
        );
        AttachmentSyncService restart() => AttachmentSyncService(
          db: sut.db,
          encryption: sut.encryption,
          auth: sut.auth,
          supabase: sut.adapter,
          blobStore: primary,
          legacyBlobStore: primary,
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final reads = primary.reads;
        final retried = await restart().syncAttachments(allowUploads: false);
        expect(retried.degraded, isTrue);
        expect(primary.reads, reads + 1);
        expect(
          lines.any(
            (line) =>
                line.contains('event=sync.attachment_hold.observed') &&
                line.contains('held=false') &&
                line.contains('releaseTrigger=app_context_available'),
          ),
          isTrue,
        );
        lines.clear();
        for (var batch = 0; batch < 2; batch++) {
          final held = await restart().syncAttachments(allowUploads: false);
          expect(held.degraded, isTrue);
          expect(primary.reads, reads + 1);
        }
        expect(
          lines.where(
            (line) =>
                line.contains('event=sync.attachment_hold.observed') &&
                line.contains('held=true') &&
                line.contains('releaseTrigger=none'),
          ),
          hasLength(2),
        );
      },
    );

    for (final repaired in [false, true]) {
      test(
        'path validator releases old hold once; repaired=$repaired',
        () async {
          late _DownloadGateBlobStore primary;
          final sut = await _buildSut(
            wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          );
          addTearDown(() => _tearDownSut(sut));
          await _seedConversationAndMessage(sut);
          await _seedRemoteAttachment(sut, syncId: 'validator-recovery');
          primary.replacement = Uint8List(3);
          await sut.service.syncAttachments(allowUploads: false);
          final cursor = (await sut.db.select(sut.db.syncState).get())
              .singleWhere((row) => row.lastSyncCursor != null);
          final state =
              jsonDecode(cursor.lastSyncCursor!) as Map<String, dynamic>;
          state.remove('pathValidator');
          state['errorCode'] = 'attachment_blob_path_invalid';
          await (sut.db.update(
            sut.db.syncState,
          )..where((row) => row.id.equals(cursor.id))).write(
            SyncStateCompanion(lastSyncCursor: Value(jsonEncode(state))),
          );
          if (repaired) primary.replacement = null;
          AttachmentSyncService restart() => AttachmentSyncService(
            db: sut.db,
            encryption: sut.encryption,
            auth: sut.auth,
            supabase: sut.adapter,
            blobStore: primary,
            legacyBlobStore: primary,
          );
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final reads = primary.reads;
          final service = restart();
          final result = await service.syncAttachments(allowUploads: false);
          expect(result.downloadedCount, repaired ? 1 : 0);
          expect(primary.reads, reads + 1);
          expect(service.releasedDownloadHolds, 1);
          expect(
            lines.any(
              (line) =>
                  line.contains('releaseTrigger=path_validator_changed') &&
                  line.contains('held=false'),
            ),
            isTrue,
          );
          for (var i = 0; i < 2; i++) {
            final next = restart();
            await next.syncAttachments(allowUploads: false);
            expect(next.releasedDownloadHolds, 0);
            expect(primary.reads, reads + 1);
          }
        },
      );
    }

    test(
      'unsafe remote key is held with content-free shape evidence',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(
          sut,
          syncId: 'invalid-path',
          storagePath: 'user-1/../file.bin',
          uploadBlob: false,
        );
        final lines = <String>[];
        final calls = <Map<String, dynamic>>[];
        await _captureDownloadDiagnostics(sut, calls, lines);
        final result = await sut.service.syncAttachments(allowUploads: false);
        expect(result.degraded, isTrue);
        final receipt = lines.singleWhere(
          (line) => line.contains('stage=path_validation'),
        );
        expect(receipt, contains('errorCode=attachment_blob_path_invalid'));
        expect(receipt, contains('segmentCount=3'));
        expect(receipt, isNot(contains('user-1/../file.bin')));
        final row = calls.singleWhere(
          (row) => (row['p_fields'] as Map?)?['stage'] == 'path_validation',
        );
        final fields = Map<String, dynamic>.from(row['p_fields'] as Map)
          ..remove('trail');
        expect(row['p_event'], LogEvents.syncAttachmentDownloadDegraded.id);
        expect(row['p_error_code'], AppErrorCode.attachmentBlobPathInvalid);
        expect(
          jsonEncode(fields),
          jsonEncode({
            'stage': 'path_validation',
            'errorCode': AppErrorCode.attachmentBlobPathInvalid,
            'validatorVersion': '1',
            'segmentCount': '3',
            'generationPath': 'false',
            'ownerMatches': 'true',
            'retriable': 'false',
          }),
        );
        expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
      },
    );

    for (final condition in ['retryPolicy', 'appVersion']) {
      test(
        'permanent hold revalidates once after $condition changes',
        () async {
          late _DownloadGateBlobStore primary;
          final sut = await _buildSut(
            wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          );
          addTearDown(() => _tearDownSut(sut));
          await _seedConversationAndMessage(sut);
          await _seedRemoteAttachment(sut, syncId: 'revalidation');
          primary.replacement = Uint8List(3);
          await sut.service.syncAttachments(allowUploads: false);
          final cursor = (await sut.db.select(sut.db.syncState).get())
              .singleWhere((r) => r.lastSyncCursor != null);
          final state =
              jsonDecode(cursor.lastSyncCursor!) as Map<String, dynamic>;
          state[condition] = condition == 'retryPolicy' ? 0 : 'previous';
          await (sut.db.update(
            sut.db.syncState,
          )..where((t) => t.id.equals(cursor.id))).write(
            SyncStateCompanion(lastSyncCursor: Value(jsonEncode(state))),
          );
          final restarted = AttachmentSyncService(
            db: sut.db,
            encryption: sut.encryption,
            auth: sut.auth,
            supabase: sut.adapter,
            blobStore: primary,
            legacyBlobStore: primary,
          );
          final reads = primary.reads;
          final corrupt = await restarted.syncAttachments(allowUploads: false);
          expect(corrupt.degraded, isTrue);
          expect(primary.reads, reads + 1);
          await restarted.syncAttachments(allowUploads: false);
          expect(
            primary.reads,
            reads + 1,
            reason: 'unchanged corrupt bytes must stay blocked',
          );
          primary.replacement = null;
          final newest = (await sut.db.select(sut.db.syncState).get())
              .singleWhere((r) => r.lastSyncCursor != null);
          final recoverable =
              jsonDecode(newest.lastSyncCursor!) as Map<String, dynamic>;
          recoverable[condition] = condition == 'retryPolicy' ? 0 : 'previous';
          await (sut.db.update(
            sut.db.syncState,
          )..where((t) => t.id.equals(newest.id))).write(
            SyncStateCompanion(lastSyncCursor: Value(jsonEncode(recoverable))),
          );
          final valid = await restarted.syncAttachments(allowUploads: false);
          expect(valid.downloadedCount, 1);
          await restarted.syncAttachments(allowUploads: false);
          expect(await sut.db.select(sut.db.attachments).get(), hasLength(1));
          expect(primary.reads, reads + 2);
        },
      );
    }

    for (final timedOut in [false, true]) {
      test(
        'version context failure stays safe and bounded; timeout=$timedOut',
        () async {
          var calls = 0;
          final package = await PackageInfo.fromPlatform();
          final pending = Completer<PackageInfo>();
          addTearDown(() {
            if (!pending.isCompleted) pending.complete(package);
          });
          late _DownloadGateBlobStore primary;
          final sut = await _buildSut(
            timeouts: const SyncTimeouts(read: Duration(milliseconds: 125)),
            packageInfoLoader: () {
              calls++;
              if (timedOut) return pending.future;
              throw const FormatException('PRIVATE_VERSION');
            },
            wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          );
          addTearDown(() => _tearDownSut(sut));
          await _seedConversationAndMessage(sut);
          await _seedRemoteAttachment(sut, syncId: 'version-context');
          primary.replacement = Uint8List(3);
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final held = await sut.service.syncAttachments(allowUploads: false);
          expect(held.degraded, isTrue);
          final event = timedOut
              ? 'event=sync.attachment_hold.timed_out'
              : 'event=sync.attachment_hold.degraded';
          expect(
            lines.any(
              (line) =>
                  line.contains(event) &&
                  line.contains('stage=version_context'),
            ),
            isTrue,
          );
          expect(
            lines.every((line) => !line.contains('PRIVATE_VERSION')),
            isTrue,
          );
          await sut.service.syncAttachments(allowUploads: false);
          expect(calls, 1);
          expect(primary.reads, 1);
        },
      );
    }

    test('two batches spend one permanent recovery condition once', () async {
      late _DownloadGateBlobStore primary;
      final sut = await _buildSut(
        wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'one-recovery');
      primary.replacement = Uint8List(3);
      await sut.service.syncAttachments(allowUploads: false);
      final cursor = (await sut.db.select(sut.db.syncState).get()).singleWhere(
        (row) => row.lastSyncCursor != null,
      );
      final state = jsonDecode(cursor.lastSyncCursor!) as Map<String, dynamic>;
      state['retryPolicy'] = 0;
      await (sut.db.update(sut.db.syncState)
            ..where((t) => t.id.equals(cursor.id)))
          .write(SyncStateCompanion(lastSyncCursor: Value(jsonEncode(state))));
      AttachmentSyncService restart() => AttachmentSyncService(
        db: sut.db,
        encryption: sut.encryption,
        auth: sut.auth,
        supabase: sut.adapter,
        blobStore: primary,
        legacyBlobStore: primary,
      );
      final reads = primary.reads;
      final results = await Future.wait([
        restart().syncAttachments(allowUploads: false),
        restart().syncAttachments(allowUploads: false),
      ]);
      expect(results.every((result) => result.degraded), isTrue);
      expect(primary.reads, reads + 1);
      expect(await sut.db.select(sut.db.attachments).get(), isEmpty);
      await restart().syncAttachments(allowUploads: false);
      expect(primary.reads, reads + 1);
    });

    for (final timedOut in [false, true]) {
      test(
        'failed availability probe remains bounded; timeout=$timedOut',
        () async {
          var now = DateTime.utc(2026, 10, 23);
          late _DownloadGateBlobStore primary;
          late _DownloadGateBlobStore legacy;
          final sut = await _buildSut(
            now: () => now,
            wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
            wrapLegacyBlobStore: (store) =>
                legacy = _DownloadGateBlobStore(store),
          );
          addTearDown(() => _tearDownSut(sut));
          await _seedConversationAndMessage(sut);
          await _seedRemoteAttachment(sut, syncId: 'probe-recovery');
          primary.failure = RemoteBlobStoreException.fromDownloadError(
            const FormatException('missing'),
            status: 404,
          );
          legacy.failure = primary.failure;
          await sut.service.syncAttachments(allowUploads: false);
          final reads = primary.reads + legacy.reads;
          primary.failure = null;
          legacy.failure = null;
          final Object failure = timedOut
              ? TimeoutException('PRIVATE_HOST')
              : const SocketException('Failed host lookup: PRIVATE_HOST');
          primary.listFailure = failure;
          legacy.listFailure = failure;
          now = now.add(const Duration(hours: 6));
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final held = await sut.service.syncAttachments(allowUploads: false);
          expect(held.degraded, isTrue);
          expect(primary.reads + legacy.reads, reads);
          final event = timedOut
              ? 'event=sync.attachment_hold.timed_out'
              : 'event=sync.attachment_hold.degraded';
          expect(
            lines.where(
              (line) =>
                  line.contains(event) &&
                  line.contains('stage=availability_probe'),
            ),
            hasLength(2),
          );
          expect(lines.every((line) => !line.contains('PRIVATE_HOST')), isTrue);
          final probes = primary.probes + legacy.probes;
          final restarted = AttachmentSyncService(
            db: sut.db,
            encryption: sut.encryption,
            auth: sut.auth,
            supabase: sut.adapter,
            blobStore: primary,
            legacyBlobStore: legacy,
            now: () => now,
          );
          await restarted.syncAttachments(allowUploads: false);
          expect(primary.probes + legacy.probes, probes);
          primary.listFailure = null;
          legacy.listFailure = null;
          now = now.add(const Duration(hours: 6));
          final recovered = await restarted.syncAttachments(
            allowUploads: false,
          );
          expect(recovered.downloadedCount, 1);
          await restarted.syncAttachments(allowUploads: false);
          expect(primary.reads + legacy.reads, reads + 1);
          expect(await sut.db.select(sut.db.attachments).get(), hasLength(1));
        },
      );
    }

    test('real key replacement recovers a permanent decrypt hold', () async {
      late _DownloadGateBlobStore primary;
      final sut = await _buildSut(
        wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'key-repaired');
      await sut.encryption.initializeWithPassphrase(
        'wrong-test-key',
        Uint8List.fromList(List.generate(32, (i) => i + 1)),
      );
      final failed = await sut.service.syncAttachments(allowUploads: false);
      expect(failed.degraded, isTrue);
      final reads = primary.reads;
      final restoredKey = await initTestEncryption();
      final restarted = AttachmentSyncService(
        db: sut.db,
        encryption: restoredKey,
        auth: sut.auth,
        supabase: sut.adapter,
        blobStore: primary,
        legacyBlobStore: primary,
      );
      final recovered = await restarted.syncAttachments(allowUploads: false);
      expect(recovered.success, isTrue, reason: recovered.error);
      expect(recovered.downloadedCount, 1);
      await restarted.syncAttachments(allowUploads: false);
      expect(primary.reads, reads + 1);
      expect(await sut.db.select(sut.db.attachments).get(), hasLength(1));
    });

    test(
      'missing blob is probed at a bounded interval and restored once',
      () async {
        var now = DateTime.utc(2026, 10, 23);
        late _DownloadGateBlobStore primary;
        late _DownloadGateBlobStore legacy;
        final sut = await _buildSut(
          now: () => now,
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          wrapLegacyBlobStore: (store) =>
              legacy = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'restored-blob');
        primary.failure = RemoteBlobStoreException.fromDownloadError(
          const FormatException('missing'),
          status: 404,
        );
        legacy.failure = primary.failure;
        await sut.service.syncAttachments(allowUploads: false);
        final reads = primary.reads + legacy.reads;
        final restarted = AttachmentSyncService(
          db: sut.db,
          encryption: sut.encryption,
          auth: sut.auth,
          supabase: sut.adapter,
          blobStore: primary,
          legacyBlobStore: legacy,
          now: () => now,
        );
        primary.failure = null;
        legacy.failure = null;
        await restarted.syncAttachments(allowUploads: false);
        expect(primary.reads + legacy.reads, reads);
        now = now.add(const Duration(hours: 6));
        final recovered = await restarted.syncAttachments(allowUploads: false);
        expect(recovered.downloadedCount, 1);
        await restarted.syncAttachments(allowUploads: false);
        expect(primary.reads + legacy.reads, reads + 1);
        expect(await sut.db.select(sut.db.attachments).get(), hasLength(1));
      },
    );

    test(
      'a new installed app version releases one permanent attempt',
      () async {
        late _DownloadGateBlobStore primary;
        final sut = await _buildSut(
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'app-upgrade');
        primary.replacement = Uint8List(3);
        await sut.service.syncAttachments(allowUploads: false);
        final reads = primary.reads;
        PackageInfo.setMockInitialValues(
          appName: 'UnboundChat',
          packageName: 'test',
          version: '1.5.177',
          buildNumber: '562',
          buildSignature: '',
        );
        primary.replacement = null;
        final restarted = AttachmentSyncService(
          db: sut.db,
          encryption: sut.encryption,
          auth: sut.auth,
          supabase: sut.adapter,
          blobStore: primary,
          legacyBlobStore: primary,
        );
        final recovered = await restarted.syncAttachments(allowUploads: false);
        expect(recovered.downloadedCount, 1);
        await restarted.syncAttachments(allowUploads: false);
        expect(primary.reads, reads + 1);
      },
    );

    test('key loss during a completed download retries after unlock', () async {
      var now = DateTime.utc(2026, 10, 19);
      var lockOnRead = true;
      Future<void>? cleared;
      late _Sut sut;
      sut = await _buildSut(
        now: () => now,
        wrapBlobStore: (store) => _TrackingBlobStore(
          store,
          [],
          afterRead: () {
            if (lockOnRead) {
              lockOnRead = false;
              cleared = sut.encryption.clearKey();
            }
          },
        ),
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'att-locked');
      final locked = await sut.service.syncAttachments(allowUploads: false);
      expect(locked.degraded, isTrue);
      await cleared;
      final unlockedEncryption = await initTestEncryption();
      final restarted = AttachmentSyncService(
        db: sut.db,
        encryption: unlockedEncryption,
        auth: sut.auth,
        supabase: sut.adapter,
        blobStore: sut.primaryBlobStore,
        legacyBlobStore: sut.primaryBlobStore,
        now: () => now,
      );
      now = now.add(const Duration(minutes: 2));
      final recovered = await restarted.syncAttachments(allowUploads: false);
      expect(recovered.success, isTrue, reason: recovered.error);
      expect(recovered.downloadedCount, 1);
    });

    test(
      'verified cached bytes repair a stale local row without network',
      () async {
        late _DownloadGateBlobStore primary;
        final sut = await _buildSut(
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        final message = await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-cache');
        final cachedPath = p.join(
          sut.attachmentsDir.path,
          'att-cache-photo.jpg',
        );
        await _writeLocalFile(cachedPath, List.generate(24, (i) => i));
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: message.id,
                filePath: p.join(sut.attachmentsDir.path, 'missing'),
                fileName: 'photo.jpg',
                type: AttachmentType.image,
                fileSize: 24,
                syncId: const Value('att-cache'),
              ),
            );
        final result = await sut.service.syncAttachments(allowUploads: false);
        expect(result.success, isTrue, reason: result.error);
        final row = await sut.db.select(sut.db.attachments).getSingle();
        expect(row.filePath, cachedPath);
        expect(primary.reads, 0);
      },
    );

    test(
      'transient failure waits across service recreation then recovers',
      () async {
        var now = DateTime.utc(2026, 10, 19);
        late _DownloadGateBlobStore primary;
        late _DownloadGateBlobStore legacy;
        final sut = await _buildSut(
          now: () => now,
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          wrapLegacyBlobStore: (store) =>
              legacy = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-network');
        primary.failure = const SocketException('offline');
        legacy.failure = const SocketException('offline');
        final first = await sut.service.syncAttachments(allowUploads: false);
        expect(first.success, isFalse);
        final reads = primary.reads + legacy.reads;
        final restarted = AttachmentSyncService(
          db: sut.db,
          encryption: sut.encryption,
          auth: sut.auth,
          supabase: sut.adapter,
          blobStore: primary,
          legacyBlobStore: legacy,
          now: () => now,
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await restarted.syncAttachments(allowUploads: false);
        final receipt = lines.singleWhere(
          (line) => line.contains('event=sync.attachment_hold.observed'),
        );
        expect(receipt, contains('holdKind=timed'));
        expect(receipt, contains('attempt=1'));
        expect(
          receipt,
          contains(
            'nextRetryAt=${now.add(const Duration(minutes: 1)).millisecondsSinceEpoch}',
          ),
        );
        expect(receipt, isNot(contains('att-network')));
        expect(
          primary.reads + legacy.reads,
          reads,
          reason: 'a new cycle must not re-download before backoff expires',
        );
        primary.failure = null;
        legacy.failure = null;
        now = now.add(const Duration(minutes: 2));
        final recovered = await restarted.syncAttachments(allowUploads: false);
        expect(recovered.success, isTrue, reason: recovered.error);
        expect(recovered.downloadedCount, 1);
      },
    );

    test(
      'auth refusal blocks the rest of the batch until its cooldown',
      () async {
        var now = DateTime.utc(2026, 10, 19);
        late _DownloadGateBlobStore primary;
        late _DownloadGateBlobStore legacy;
        final sut = await _buildSut(
          now: () => now,
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          wrapLegacyBlobStore: (store) =>
              legacy = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        for (var index = 0; index < 3; index++) {
          await _seedRemoteAttachment(sut, syncId: 'att-auth-$index');
        }
        primary.failure = RemoteBlobStoreException.fromDownloadError(
          const FormatException('auth'),
          status: 403,
        );
        final first = await sut.service.syncAttachments(allowUploads: false);
        expect(first.degraded, isTrue);
        expect(primary.reads, 1);
        expect(legacy.reads, 0);
        await sut.service.syncAttachments(allowUploads: false);
        expect(primary.reads, 1);
        primary.failure = null;
        now = now.add(const Duration(minutes: 16));
        final recovered = await sut.service.syncAttachments(
          allowUploads: false,
        );
        expect(recovered.success, isTrue, reason: recovered.error);
        expect(recovered.downloadedCount, 3);
      },
    );

    test(
      'a truncated completed download is held until the envelope changes',
      () async {
        late _DownloadGateBlobStore primary;
        final sut = await _buildSut(
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(sut, syncId: 'att-truncated');
        primary.replacement = Uint8List(3);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await sut.service.syncAttachments(allowUploads: false);
        expect(result.degraded, isTrue);
        final completed = lines.indexWhere(
          (line) =>
              line.contains('stage=primary_blob_download') &&
              line.contains('status=completed'),
        );
        final failure = lines.indexWhere(
          (line) =>
              line.contains('errorCode=attachment_blob_truncated') &&
              line.contains('stage=decrypt'),
        );
        expect(completed, greaterThanOrEqualTo(0));
        expect(failure, greaterThan(completed));
        expect(
          lines.any((line) => line.contains('errorCode=StateError')),
          isFalse,
        );
        final reads = primary.reads;
        primary.replacement = null;
        await sut.service.syncAttachments(allowUploads: false);
        expect(primary.reads, reads);
        await sut.adapter
            .from('sync_attachments')
            .update({'revision': 2, 'base_revision': 1})
            .eq('sync_id', 'att-truncated');
        final repaired = await sut.service.syncAttachments(allowUploads: false);
        expect(repaired.success, isTrue, reason: repaired.error);
        expect(repaired.downloadedCount, 1);
      },
    );

    test('repeated network faults grow the saved retry delay', () async {
      var now = DateTime.utc(2026, 10, 19);
      late _DownloadGateBlobStore primary;
      final sut = await _buildSut(
        now: () => now,
        wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'att-backoff');
      primary.failure = const SocketException('offline');
      await sut.service.syncAttachments(allowUploads: false);
      expect(primary.reads, 1);
      now = now.add(const Duration(minutes: 1));
      await sut.service.syncAttachments(allowUploads: false);
      expect(primary.reads, 2);
      now = now.add(const Duration(minutes: 1));
      await sut.service.syncAttachments(allowUploads: false);
      expect(primary.reads, 2, reason: 'the second delay must be two minutes');
      now = now.add(const Duration(minutes: 1));
      await sut.service.syncAttachments(allowUploads: false);
      expect(primary.reads, 3);
    });

    test(
      'two missing stores keep a visible row and never re-download unchanged bytes',
      () async {
        late _DownloadGateBlobStore primary;
        late _DownloadGateBlobStore legacy;
        final sut = await _buildSut(
          wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
          wrapLegacyBlobStore: (store) =>
              legacy = _DownloadGateBlobStore(store),
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-unavailable',
          uploadBlob: false,
        );
        primary.failure = RemoteBlobStoreException.fromDownloadError(
          const FormatException('missing'),
          status: 404,
        ).withAction('sign-download');
        legacy.failure = RemoteBlobStoreException.fromDownloadError(
          const FormatException('missing'),
          status: 404,
        );
        final calls = <Map<String, dynamic>>[];
        await _captureDownloadDiagnostics(sut, calls, <String>[]);
        await sut.service.syncAttachments(allowUploads: false);
        final fields = calls
            .where(
              (row) =>
                  row['p_event'] == LogEvents.syncAttachmentDownloadDegraded.id,
            )
            .map((row) => row['p_fields'] as Map)
            .where((fields) => fields.containsKey('store'))
            .toList();
        expect(fields.map((row) => row['store']), [
          'primary_blob_download',
          'legacy_blob_download',
        ]);
        expect(fields.map((row) => row['blobAction']), [
          'sign_download',
          'get',
        ]);
        for (final (row, error) in [
          (fields.first, primary.failure as RemoteBlobStoreException),
          (fields.last, legacy.failure as RemoteBlobStoreException),
        ]) {
          expect(row, containsPair('sourceFailureRef', error.sourceFailureRef));
          expect(row, containsPair('syncPhase', 'attachment_download'));
          expect(row, containsPair('failureSubtype', 'get_not_found'));
          expect(row, containsPair('httpStatus', '404'));
        }
        final reads = primary.reads + legacy.reads;
        final rows = await sut.db.select(sut.db.attachments).get();
        expect(
          rows,
          hasLength(1),
          reason: 'existing missing-file UI needs a row',
        );
        expect(await File(rows.single.filePath).exists(), isFalse);
        await sut.service.syncAttachments(allowUploads: false);
        expect(primary.reads + legacy.reads, reads);
      },
    );
  });
}

RemoteBlobStoreException _offlineDownloadFailure(
  RemoteBlobStoreFailureSubtype subtype,
) {
  const dnsFailure = SocketException('Failed host lookup: private-canary');
  return RemoteBlobStoreException.typed(
    'Attachment blob download did not complete',
    subtype: subtype,
    isRetriable: true,
    cause: subtype == RemoteBlobStoreFailureSubtype.getHttp5xx
        ? DioException(
            requestOptions: RequestOptions(),
            type: DioExceptionType.receiveTimeout,
            error: dnsFailure,
          )
        : dnsFailure,
    action: RemoteBlobAction.get,
  );
}

void _registerRealtimeOfflineDownloads() {
  for (final (name, subtype, direct, event) in [
    (
      'wrapped download degrades the pull',
      RemoteBlobStoreFailureSubtype.network,
      false,
      LogEvents.syncPullDegraded,
    ),
    (
      'direct blob download degrades the pull',
      RemoteBlobStoreFailureSubtype.network,
      true,
      LogEvents.syncPullDegraded,
    ),
    (
      'recognized timeout wins',
      RemoteBlobStoreFailureSubtype.getTimeout,
      false,
      LogEvents.syncPullTimedOut,
    ),
    (
      'blob-only timeout keeps the pull failure',
      RemoteBlobStoreFailureSubtype.getHttp5xx,
      false,
      LogEvents.syncPullFailed,
    ),
  ]) {
    test('realtime offline download: $name', () async {
      final blob = _offlineDownloadFailure(subtype);
      expect(blob.knownOffline, isTrue);
      expect(blob.timedOut, subtype != RemoteBlobStoreFailureSubtype.network);
      late _DownloadGateBlobStore store;
      final sut = await _buildSut(
        wrapBlobStore: (inner) =>
            store = _DownloadGateBlobStore(inner)..failure = blob,
      );
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(sut, syncId: 'offline-download');
      final battery = _DiagnosticBattery();
      when(
        () => battery.lastKnownInfo,
      ).thenReturn(const BatteryInfo(isAvailable: false));
      when(
        () => sut.auth.bootstrapCiphertextSession(),
      ).thenAnswer((_) async => true);
      final pull = _DiagnosticPull();
      when(() => pull.apply(runId: any(named: 'runId'))).thenAnswer((_) async {
        if (direct) throw blob;
        return sync.SyncResult.success();
      });
      final realtime = _DiagnosticRealtime();
      final health = SyncHealthMonitor();
      addTearDown(health.dispose);
      final attachments = AttachmentSyncOrchestrator(
        db: sut.db,
        supabase: sut.adapter,
        auth: sut.auth,
        encryption: sut.encryption,
        batteryService: battery,
        realtime: realtime,
        pull: pull,
        attachmentSyncService: sut.service,
      )..setEnabled(true);
      final capture = SilentErrorLogCapture()..install();
      addTearDown(capture.clear);
      final (trigger, state) = _buildRealtimeSync(
        sut: sut,
        sentryHost: SentryService(analytics: AnalyticsService()),
        ownershipGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('user-1'),
          currentSupabaseUserId: () => 'user-1',
        ),
        realtime: realtime,
        pull: pull,
        attachments: attachments,
        health: health,
      );

      await trigger.triggerPull();

      final offline = event == LogEvents.syncPullDegraded;
      final status = state.currentStatus;
      final reason = offline
          ? sync.SyncStatusReason.networkErrorWillRetry
          : sync.SyncStatusReason.realtimePullFailed;
      expect(store.reads, direct ? 0 : 1);
      expect(state.isSyncing, isFalse);
      expect(
        status.state,
        offline ? sync.SyncState.offline : sync.SyncState.error,
      );
      expect(status.reason, reason);
      expect(status.errorMessage == blob.errorCode, isTrue);
      final started = capture.lines.where(
        (line) => line.contains('event=${LogEvents.syncPullStarted.id} '),
      );
      expect(started.length, 1);
      final runRef = RegExp(r'runRef=\S+').firstMatch(started.single)?.group(0);
      expect(runRef != null, isTrue);
      final terminal = capture.lines.where(
        (line) => [
          LogEvents.syncPullDegraded,
          LogEvents.syncPullTimedOut,
          LogEvents.syncPullFailed,
        ].any((event) => line.contains('event=${event.id} ')),
      );
      expect(terminal.length, 1);
      final receipt = terminal.single;
      expect(receipt.contains('event=${event.id} '), isTrue);
      final level = event == LogEvents.syncPullFailed ? ' ERROR ' : ' WARNING ';
      expect(receipt.contains(level), isTrue);
      expect(receipt.contains(runRef!), isTrue);
      expect(receipt.contains('trigger=realtime '), isTrue);
      expect(receipt.contains('elapsedMs='), isTrue);
      expect(
        receipt.contains(
          'reason=${offline ? 'network_error_will_retry' : 'realtime_pull_failed'} ',
        ),
        isTrue,
      );
    });
  }
}

(RealtimeSyncTrigger, SyncStateMachine) _buildRealtimeSync({
  required _Sut sut,
  required SentryService sentryHost,
  required SyncIdentityGuard ownershipGuard,
  required RealtimeSubscription realtime,
  required PullPipeline pull,
  required AttachmentSyncOrchestrator attachments,
  required SyncHealthMonitor health,
}) {
  final state = SyncStateMachine(sentryHost);
  addTearDown(state.dispose);
  final queue = SyncQueueManager(sut.db);
  final postSync = PostSyncHooks(
    db: sut.db,
    supabase: sut.adapter,
    state: state,
    queueManager: queue,
    auth: sut.auth,
    healthMonitor: health,
  );
  final trigger = RealtimeSyncTrigger(
    ownershipGuard: ownershipGuard,
    realtime: realtime,
    state: state,
    auth: sut.auth,
    runtimeV2Sync: null,
    pull: pull,
    attachments: attachments,
    postSync: postSync,
    queueManager: queue,
    healthMonitor: health,
    reconciliationPending: () => false,
    localAccountResetPending: () => false,
    explicitlyDisabled: (_) async => false,
  );
  return (trigger, state);
}

Future<AppLogger> _captureDownloadDiagnostics(
  _Sut sut,
  List<Map<String, dynamic>> calls,
  List<String> lines,
) async {
  SharedPreferences.setMockInitialValues({});
  final analytics = AnalyticsService(
    emitRemotely: true,
    rpc: (_, params) async {
      calls.add(params);
      return 'recorded';
    },
  );
  addTearDown(analytics.dispose);
  await analytics.initialize();
  await analytics.setEnabled(true);
  final previous = AppLogger.instance;
  final previousDebugPrint = debugPrint;
  final logger =
      AppLogger.forTesting(
          logFile: File(p.join(sut.tempRoot.path, 'download-diagnostics.log')),
          trailClock: () => 0,
        )
        ..installSessionSink(lines.add)
        ..installRemoteSink(analytics);
  AppLogger.instanceForTesting = logger;
  debugPrint = (_, {wrapWidth}) {};
  addTearDown(() async {
    try {
      await logger.waitForPendingWrites();
    } finally {
      AppLogger.instanceForTesting = previous;
      debugPrint = previousDebugPrint;
    }
  });
  return logger;
}

enum _HeldDiagnosticRoute {
  fullDegraded,
  realtimeDegraded,
  holdReceipt,
  fullTerminal,
  realtimeTerminal,
}

void _registerHeldCursorDiagnostics(_HeldDiagnosticRoute route) {
  for (final recognized in [false, true]) {
    test('held cursor ${route.name}, recognized=$recognized', () async {
      final realtimeTerminal = route == _HeldDiagnosticRoute.realtimeTerminal;
      final realtimeDegraded = route == _HeldDiagnosticRoute.realtimeDegraded;
      final usesRealtimeTrigger = realtimeTerminal || realtimeDegraded;
      final fixture = await _HeldDiagnosticFixture.create(
        trackLegacyBlobReads: usesRealtimeTrigger,
      );
      final full = route == _HeldDiagnosticRoute.fullTerminal
          ? fixture.buildFullSync()
          : null;
      final realtime = usesRealtimeTrigger ? fixture.buildRealtimeSync() : null;
      final values = recognized
          ? _downloadCodes.indexed.map(
              (entry) => (
                _downloadStages[entry.$1 % _downloadStages.length],
                entry.$2,
              ),
            )
          : const [('synthetic_zorb_stage', 'synthetic_zorb_code')];

      for (final (stage, code) in values) {
        final cursor = await fixture.writeCursor(stage, code);
        final timedOut =
            code == AppErrorCode.attachmentDownloadOutcomeUnknown ||
            code == AppErrorCode.remoteBlobSignOutcomeUnknown;
        final expectedStage = recognized ? stage : 'unknown';
        final expectedCode = recognized ? code : 'unknown';
        final degraded = LogEvents.syncAttachmentCycleDegraded.id;
        String event;
        if (full != null) {
          final result = await full.sync();
          expect(result.success, isFalse);
          expect(result.reason, sync.SyncStatusReason.fullSyncFailed);
          expect(full.currentStatus.state, sync.SyncState.error);
          expect(full.currentStatus.lastSyncTime, isNull);
          expect(full.currentStatus.errorMessage == code, isTrue);
          event = timedOut
              ? LogEvents.syncCycleTimedOut.id
              : LogEvents.syncCycleFailed.id;
        } else if (realtime != null) {
          final (trigger, state) = realtime;
          await trigger.triggerPull();
          final status = state.currentStatus;
          expect(status.state, sync.SyncState.error);
          expect(status.reason, sync.SyncStatusReason.realtimePullFailed);
          expect(status.lastSyncTime, isNull);
          expect(status.errorMessage == code, isTrue);
          expect(state.isSyncing, isFalse);
          event = realtimeDegraded
              ? degraded
              : timedOut
              ? LogEvents.syncPullTimedOut.id
              : LogEvents.syncPullFailed.id;
        } else {
          final cycle = route == _HeldDiagnosticRoute.fullDegraded
              ? await fixture.orchestrator.runForFullSync(
                  pulledItems: 0,
                  progress: fixture.progress,
                  allowWrites: false,
                )
              : await fixture.orchestrator.runForRealtime();
          _expectOriginalHeldFailure(cycle, stage, code, timedOut);
          event = route == _HeldDiagnosticRoute.holdReceipt
              ? LogEvents.syncAttachmentHoldObserved.id
              : degraded;
        }

        await fixture.expectCursorUnchanged(
          cursor,
          stage,
          code,
          checkAllRows: usesRealtimeTrigger,
        );
        final local = fixture.localLine(event);
        if (route == _HeldDiagnosticRoute.holdReceipt) {
          final support = await fixture.logger.getSupportLogContent();
          final receipt = support
              .split('\n')
              .lastWhere((line) => line.contains('event=$event '));
          if (!recognized) {
            expect(
              [
                local,
                receipt,
              ].any((line) => line.contains(stage) || line.contains(code)),
              isFalse,
              reason:
                  'stored strings must be absent in the hold receipt and support export',
            );
          }
          for (final line in [local, receipt]) {
            expect(line, contains(' stage=$expectedStage '));
            expect(line, contains(' errorCode=$expectedCode '));
            expect(line, contains(' held=true '));
            expect(line, contains(' releaseTrigger=none'));
          }
        } else {
          final counts = fixture.crumbs(degraded).single.data!;
          expect(counts['failed'], '1');
          expect(counts['held'], '0');
          if (full != null) {
            expect(fixture.crumbs(LogEvents.syncCycleOk.id), isEmpty);
          }
          if (full != null || usesRealtimeTrigger) {
            expect(fixture.crumbs(LogEvents.syncPullOk.id), isEmpty);
          }
          final crumb = fixture.crumbs(event).single;
          final live = fixture.options.beforeBreadcrumb!(crumb, sentry.Hint());
          final attached = await fixture.options.beforeSend!(
            sentry.SentryEvent(breadcrumbs: [crumb]),
            sentry.Hint(),
          );
          final diagnostics = [
            crumb.data!,
            live!.data!,
            attached!.breadcrumbs!.single.data!,
          ];
          await Future<void>.delayed(Duration.zero);
          final remote = fixture.analyticsRows
              .where((row) => row['p_event'] == event)
              .single;
          if (!recognized) {
            expect(
              remote['p_error_code'] == code,
              isFalse,
              reason: 'stored code must be absent from the analytics envelope',
            );
            expect(
              [local, remote['p_fields'], ...diagnostics].any(
                (payload) =>
                    payload.toString().contains(stage) ||
                    payload.toString().contains(code),
              ),
              isFalse,
              reason:
                  'stored strings must be absent from logger and Play payloads',
            );
          }
          expect(remote['p_error_code'], expectedCode);
          if (!realtimeTerminal) {
            expect(crumb.data!['errorCode'], expectedCode);
          }
          final reason = realtimeTerminal
              ? 'realtime_pull_failed'
              : expectedCode;
          final analyticsFields = remote['p_fields'] as Map;
          for (final fields in [analyticsFields, ...diagnostics]) {
            expect(fields['stage'], expectedStage);
            expect(fields['reason'], reason);
          }
          for (final fields in [analyticsFields, crumb.data!]) {
            if (realtimeTerminal && timedOut) {
              expect(fields.containsKey('errorCode'), isFalse);
            } else {
              expect(fields['errorCode'], expectedCode);
            }
          }
          // Both Play passes filter out the camelCase metadata key.
          for (final fields in [
            live.data!,
            attached.breadcrumbs!.single.data!,
          ]) {
            expect(fields.containsKey('errorCode'), isFalse);
          }
          expect(local, contains(' stage=$expectedStage '));
          expect(local, contains(' reason=$reason '));
          expect(local, contains(' errorCode=$expectedCode '));
        }
        fixture.clearCapturedEvents();
      }
    });
  }
}

void _expectOriginalHeldFailure(
  AttachmentCycleResult cycle,
  String stage,
  String code,
  bool timedOut,
) {
  expect(
    cycle.state,
    timedOut ? AttachmentCycleState.timedOut : AttachmentCycleState.failed,
  );
  expect(
    cycle.failureReason,
    timedOut
        ? AttachmentCycleFailureReason.timedOut
        : AttachmentCycleFailureReason.transfer,
  );
  expect(cycle.transfers!.degraded, isTrue);
  expect(cycle.downloadPhaseCompleted, isTrue);
  expect(cycle.failedCount, 1);
  expect(cycle.heldCount, 0);
  expect(cycle.doneCount, 0);
  final cause = cycle.transfers!.cause! as AttachmentDownloadFailure;
  expect(cause.stage == stage && cause.errorCode == code, isTrue);
  expect(
    cycle.requireSuccessful,
    throwsA(
      timedOut
          ? same(cause)
          : isA<AttachmentSyncFailure>().having(
              (error) => error.cause,
              'cause',
              same(cause),
            ),
    ),
  );
}

class _HeldDiagnosticFixture {
  _HeldDiagnosticFixture(this.sut, this.primary, this.item, this.authCursor);

  final _Sut sut;
  final _DownloadGateBlobStore primary;
  final SyncStateData item;
  final SyncStateData authCursor;
  final battery = _DiagnosticBattery();
  final pull = _DiagnosticPull();
  final realtime = _DiagnosticRealtime();
  final progress = _DiagnosticProgress();
  final health = SyncHealthMonitor();
  final options = sentry.SentryFlutterOptions();
  final breadcrumbs = <sentry.Breadcrumb>[];
  final analyticsRows = <Map<String, dynamic>>[];
  final lines = <String>[];

  late final AppLogger logger;
  late final SentryService sentryHost;
  late final AttachmentSyncOrchestrator orchestrator;

  static Future<_HeldDiagnosticFixture> create({
    required bool trackLegacyBlobReads,
  }) async {
    final previousDebugPrint = debugPrint;
    debugPrint = (_, {wrapWidth}) {};
    addTearDown(() => debugPrint = previousDebugPrint);

    late _DownloadGateBlobStore primary;
    final sut = await _buildSut(
      wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
      wrapLegacyBlobStore: trackLegacyBlobReads ? (_) => primary : null,
    );
    addTearDown(() => _tearDownSut(sut));
    await sut.client.push(
      type: SyncEntityType.conversation,
      batch: [
        await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-1',
          ownerUserId: 'user-1',
        ),
      ],
    );
    await sut.client.push(
      type: SyncEntityType.message,
      batch: [
        await buildEncryptedMessageRow(
          sut.encryption,
          syncId: 'msg-1',
          conversationSyncId: 'conv-1',
          ownerUserId: 'user-1',
        ),
      ],
    );
    final conv = await insertTestConversation(sut.db, syncId: 'conv-1');
    await insertTestMessage(sut.db, conversationId: conv.id, syncId: 'msg-1');
    await _seedRemoteAttachment(sut, syncId: 'held-diagnostic-test');
    primary.failure = RemoteBlobStoreException.typed(
      'Test download authorization failure',
      subtype: RemoteBlobStoreFailureSubtype.getAuth,
      isRetriable: false,
    );
    expect(
      (await sut.service.syncAttachments(allowUploads: false)).degraded,
      isTrue,
    );
    expect(primary.reads, 1);
    final cursors = await sut.db.select(sut.db.syncState).get();
    if (trackLegacyBlobReads) {
      expect(cursors, hasLength(2));
    }
    final fixture = _HeldDiagnosticFixture(
      sut,
      primary,
      cursors.singleWhere((row) => row.lastSyncAt == null),
      cursors.singleWhere((row) => row.lastSyncAt != null),
    );
    addTearDown(fixture.health.dispose);
    await fixture.installLogger();
    fixture.stubServices();
    return fixture;
  }

  Future<void> installLogger() async {
    SharedPreferences.setMockInitialValues({});
    final analytics = AnalyticsService(
      emitRemotely: true,
      tokenBucket: TelemetryTokenBucket(
        preferences: await SharedPreferences.getInstance(),
        capacity: 1000,
      ),
      rpc: (_, parameters) async {
        analyticsRows.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    await analytics.setEnabled(true);
    addTearDown(analytics.dispose);
    sentryHost = SentryService(analytics: analytics);
    PlayDiagnosticsPrivacy(
      sentryHost.privacyPolicy,
    ).configurePrivacyOptions(options);
    final previousLogger = AppLogger.instance;
    logger =
        AppLogger.forTesting(
            logFile: File(p.join(sut.tempRoot.path, 'held.log')),
          )
          ..installSessionSink(lines.add)
          ..installRemoteSink(analytics)
          ..installBreadcrumbSink((message, {category, type, data}) {
            breadcrumbs.add(
              sentry.Breadcrumb(
                message: message,
                category: category,
                type: type,
                data: data,
              ),
            );
          });
    AppLogger.instanceForTesting = logger;
    addTearDown(() async {
      await logger.waitForPendingWrites();
      AppLogger.instanceForTesting = previousLogger;
    });
  }

  void stubServices() {
    when(
      () => battery.lastKnownInfo,
    ).thenReturn(const BatteryInfo(isAvailable: false));
    when(() => progress.pendingAttachments).thenReturn(0);
    when(
      () => progress.startAttachmentPhase(allowUploads: false),
    ).thenAnswer((_) async {});
    when(
      () => sut.auth.bootstrapCiphertextSession(),
    ).thenAnswer((_) async => true);
    orchestrator = AttachmentSyncOrchestrator(
      db: sut.db,
      supabase: sut.adapter,
      auth: sut.auth,
      encryption: sut.encryption,
      batteryService: battery,
      realtime: realtime,
      pull: pull,
      attachmentSyncService: sut.service,
    )..setEnabled(true);
  }

  SyncIdentityGuard get ownershipGuard => SyncIdentityGuard(
    identity: LocalDataIdentity.authenticated('user-1'),
    currentSupabaseUserId: () => 'user-1',
  );

  sync.SyncService buildFullSync() {
    final storage = MockSecureStorageService();
    when(() => storage.read('sync_enabled')).thenAnswer((_) async => null);
    when(
      () => sut.auth.beginArgon2idSyncCiphertextMigration(),
    ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
    final service = sync.SyncService(
      db: sut.db,
      consentStorage: storage,
      encryption: sut.encryption,
      auth: sut.auth,
      queueManager: SyncQueueManager(sut.db),
      batteryService: battery,
      healthMonitor: health,
      sentry: sentryHost,
      ownershipGuard: ownershipGuard,
      syncWriteAccess: () => EntitlementDecision.unknown,
      attachmentSyncService: sut.service,
      supabase: sut.adapter,
    )..setAttachmentSyncEnabled(true);
    addTearDown(service.dispose);
    return service;
  }

  (RealtimeSyncTrigger, SyncStateMachine) buildRealtimeSync() {
    when(
      () => pull.apply(runId: any(named: 'runId')),
    ).thenAnswer((_) async => sync.SyncResult.success());
    return _buildRealtimeSync(
      sut: sut,
      sentryHost: sentryHost,
      ownershipGuard: ownershipGuard,
      realtime: realtime,
      pull: pull,
      attachments: orchestrator,
      health: health,
    );
  }

  Future<String> writeCursor(String stage, String code) async {
    final original = jsonDecode(item.lastSyncCursor!) as Map<String, dynamic>;
    final cursor = jsonEncode({...original, 'stage': stage, 'errorCode': code});
    await (sut.db.update(sut.db.syncState)
          ..where((row) => row.id.equals(item.id)))
        .write(SyncStateCompanion(lastSyncCursor: Value(cursor)));
    return cursor;
  }

  Future<void> expectCursorUnchanged(
    String cursor,
    String stage,
    String code, {
    required bool checkAllRows,
  }) async {
    expect(primary.reads, 1);
    final query = sut.db.select(sut.db.syncState);
    if (!checkAllRows) {
      query.where((row) => row.id.isIn([item.id, authCursor.id]));
    }
    final rows = await query.get();
    expect(
      rows,
      unorderedEquals([
        item.copyWith(lastSyncCursor: Value(cursor)),
        authCursor,
      ]),
    );
    expect(sut.service.downloadQuarantine.single.step == stage, isTrue);
    expect(sut.service.downloadQuarantine.single.summary == code, isTrue);
  }

  Iterable<sentry.Breadcrumb> crumbs(String event) =>
      breadcrumbs.where((crumb) => crumb.message == event);

  String localLine(String event) =>
      lines.singleWhere((line) => line.contains('event=$event '));

  void clearCapturedEvents() {
    breadcrumbs.clear();
    analyticsRows.clear();
    lines.clear();
  }
}
