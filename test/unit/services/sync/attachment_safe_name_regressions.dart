// SPDX-License-Identifier: MIT
part of 'attachment_sync_service_test.dart';

void attachmentSafeNameRegressions() {
  test(
    'new downloads keep display names and use portable storage names',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      final names = [
        ('/etc/photo.jpg', 'photo.jpg'),
        (r'C:\Windows\photo.jpg', 'photo.jpg'),
        (r'\\server\share\photo.jpg', 'photo.jpg'),
        (r'../mixed\photo.jpg', 'photo.jpg'),
        ('a\x00b\x1f.txt', 'ab.txt'),
        ('CON.txt', 'att-5.txt'),
        ('report. ', 'att-6'),
        ('', 'att-7'),
        ('写真😀.png', '写真😀.png'),
        ('${'x' * 250}.pdf', null),
      ];
      for (var i = 0; i < names.length; i++) {
        await _seedRemoteAttachment(
          sut,
          syncId: 'att-$i',
          fileName: names[i].$1,
        );
      }
      final result = await sut.service.syncAttachments(allowUploads: false);
      expect(result.success, isTrue, reason: result.error);
      final rows = await sut.db.select(sut.db.attachments).get();
      expect(rows, hasLength(names.length));
      for (var i = 0; i < names.length; i++) {
        final row = rows.singleWhere((row) => row.syncId == 'att-$i');
        expect(row.fileName, names[i].$1);
        expect(p.dirname(row.filePath), sut.attachmentsDir.path);
        if (names[i].$2 != null) {
          expect(p.basename(row.filePath), 'att-$i-${names[i].$2}');
        } else {
          expect(p.basename(row.filePath).length, lessThanOrEqualTo(200));
          expect(row.filePath, endsWith('.pdf'));
        }
        expect(await File(row.filePath).length(), 24);
      }
      expect(
        sut.attachmentsDir.listSync().whereType<File>().any(
          (file) => file.path.endsWith('.part'),
        ),
        isFalse,
      );
    },
  );

  for (final missing in [false, true]) {
    test(
      'remote id cannot escape ${missing ? 'sentinel' : 'part'} paths',
      () async {
        final sut = await _buildSut(
          wrapLegacyBlobStore: missing
              ? (store) => _DownloadGateBlobStore(store)
                  ..failure = RemoteBlobStoreException.fromDownloadError(
                    const StorageException('missing', statusCode: '404'),
                  )
              : null,
        );
        addTearDown(() => _tearDownSut(sut));
        await _seedConversationAndMessage(sut);
        await _seedRemoteAttachment(
          sut,
          syncId: '../../remote/id',
          storagePath: 'user-1/safe-blob/file.bin',
          fileName: '../../photo.jpg',
          uploadBlob: !missing,
        );
        final result = await sut.service.syncAttachments(allowUploads: false);
        expect(result.success, !missing);
        final row = (await sut.db.select(sut.db.attachments).get()).single;
        expect(p.dirname(row.filePath), sut.attachmentsDir.path);
        expect(
          p.basename(row.filePath),
          missing ? '.id.unavailable' : 'id-photo.jpg',
        );
        expect(await File(row.filePath).exists(), !missing);
      },
    );
  }

  test(
    'existing rows keep their stored path despite unsafe display names',
    () async {
      late _DownloadGateBlobStore primary;
      final sut = await _buildSut(
        wrapBlobStore: (store) => primary = _DownloadGateBlobStore(store),
      );
      addTearDown(() => _tearDownSut(sut));
      final message = await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(
        sut,
        syncId: 'att-existing',
        fileName: '../../../CON.txt',
        uploadBlob: false,
      );
      final stored = File(
        p.join(sut.attachmentsDir.path, 'old', 'original.txt'),
      );
      await stored.parent.create();
      await stored.writeAsBytes(List.generate(24, (i) => i));
      await sut.db
          .into(sut.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: stored.path,
              fileName: '../../../CON.txt',
              type: AttachmentType.document,
              fileSize: 24,
              syncId: const Value('att-existing'),
            ),
          );
      final result = await sut.service.syncAttachments(allowUploads: false);
      expect(result.success, isTrue, reason: result.error);
      expect(result.downloadedCount, 0);
      expect(primary.reads, 0);
      final row = (await sut.db.select(sut.db.attachments).get()).single;
      expect(row.filePath, stored.path);
      expect(row.fileName, '../../../CON.txt');
      expect(await stored.length(), 24);
    },
  );

  test(
    'synced traversal name cannot escape the attachment directory',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _tearDownSut(sut));
      await _seedConversationAndMessage(sut);
      await _seedRemoteAttachment(
        sut,
        syncId: 'att-safe',
        fileName: '../../../shared_prefs/x.xml',
      );
      // Make the old join traversable so this checks an actual escaped write,
      // rather than merely failing because an intermediate folder is absent.
      await Directory(p.join(sut.attachmentsDir.path, 'att-safe-..')).create();
      final outside = File(
        p.join(p.dirname(sut.attachmentsDir.path), 'shared_prefs', 'x.xml'),
      );
      await outside.parent.create();

      final result = await sut.service.syncAttachments(allowUploads: false);
      expect(result.success, isTrue, reason: result.error);
      final row = (await sut.db.select(sut.db.attachments).get()).single;
      expect(
        p.isWithin(sut.attachmentsDir.path, p.normalize(row.filePath)),
        isTrue,
      );
      expect(await outside.exists(), isFalse);
      expect(row.fileName, '../../../shared_prefs/x.xml');
      expect(p.basename(row.filePath), 'att-safe-x.xml');
      expect(await File(row.filePath).length(), 24);
    },
  );
}
