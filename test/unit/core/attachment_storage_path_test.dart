// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/utils/attachment_storage_path.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  String safe(String name, {String id = 'attachment-id'}) =>
      AttachmentStoragePath.safeFileName(name, attachmentId: id);

  test('keeps only the final segment on every platform', () {
    for (final name in [
      '../report.txt',
      '../../../shared_prefs/report.txt',
      '/etc/report.txt',
      r'C:\Windows\report.txt',
      r'\\server\share\report.txt',
      r'../mixed\folder/report.txt',
    ]) {
      expect(safe(name), 'report.txt', reason: name);
    }
    expect(safe(r'C:report.txt'), 'Creport.txt');
  });

  test('removes NUL, controls and Windows forbidden punctuation', () {
    expect(safe('a\x00b\x1fc\x7fd\x85e.txt'), 'abcde.txt');
    expect(safe('a<>:"|?*b.txt'), 'ab.txt');
  });

  test('empty and dot names fall back to a safe id', () {
    for (final name in ['', '.', '..', '...', ' ', '\x00\x01', 'a/']) {
      expect(safe(name), 'attachment-id', reason: name);
    }
    expect(safe('', id: '../../safe-id'), 'safe-id');
    expect(safe('', id: r'..\NUL'), 'attachment');
    expect(safe('', id: ''), 'attachment');
  });

  test('Windows device names use the id and keep the extension', () {
    for (final stem in [
      'CON',
      'prn',
      'AUX',
      'NUL',
      'CLOCK\$',
      'CONIN\$',
      'CONOUT\$',
      for (var i = 1; i <= 9; i++) ...['COM$i', 'LPT$i'],
      'COM¹',
      'LPT²',
      'COM³',
      'CON ',
    ]) {
      expect(safe('$stem.txt'), 'attachment-id.txt', reason: stem);
    }
    expect(safe('COM10.txt'), 'COM10.txt');
    expect(safe('CONsole.txt'), 'CONsole.txt');
  });

  test('trailing dots and spaces use a safe variant', () {
    expect(safe('report.'), 'attachment-id');
    expect(safe('report.txt. '), 'attachment-id.txt');
    expect(safe('report '), 'attachment-id');
    expect(safe('...'), 'attachment-id');
  });

  test('bounds bytes, preserves the extension and never splits Unicode', () {
    for (final stem in ['a' * 300, '😀' * 300, 'č' * 300]) {
      final name = safe('$stem.pdf');
      expect(utf8.encode(name).length, lessThanOrEqualTo(200));
      expect(name, endsWith('.pdf'));
      expect(name, isNot(contains('\uFFFD')));
      final file = AttachmentStoragePath.forAttachment(
        p.absolute('attachments'),
        attachmentId: 'id' * 100,
        fileName: '$stem.pdf',
      );
      expect(utf8.encode(p.basename(file)).length, lessThanOrEqualTo(200));
      expect(file, endsWith('.pdf'));
    }
    expect(
      utf8.encode(safe('name.${'x' * 300}')).length,
      lessThanOrEqualTo(200),
    );
  });

  test('preserves Unicode and ordinary names', () {
    for (final name in ['写真😀.png', 'izvješće.pdf', 'résumé.txt', '.hidden']) {
      expect(safe(name), name);
    }
  });

  test('new paths also sanitize names derived from a remote id', () {
    final root = p.absolute('attachments');
    final result = AttachmentStoragePath.forAttachment(
      root,
      attachmentId: r'../../C:\bad\id',
      fileName: '../photo.png',
    );
    expect(p.dirname(result), root);
    expect(p.basename(result), 'id-photo.png');
  });

  test('Windows containment handles drives and UNC without folding names', () {
    final windows = p.Context(style: p.Style.windows);
    const root = r'C:\Attachments';
    expect(
      AttachmentStoragePath.withinDirectory(
        root,
        'ÉCOLE.PNG',
        context: windows,
      ),
      '$root\\ÉCOLE.PNG',
    );
    for (final candidate in [
      r'..\outside.txt',
      r'C:\other\outside.txt',
      r'D:\Attachments\outside.txt',
      r'\\server\share\outside.txt',
      r'../mixed\..\outside.txt',
      r'C:\Attachments',
    ]) {
      expect(
        () => AttachmentStoragePath.withinDirectory(
          root,
          candidate,
          context: windows,
        ),
        throwsA(isA<AttachmentPathException>()),
      );
    }
  });

  test('containment refuses escapes with a stable code and no private log', () {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final root = p.absolute('attachments');
    for (final candidate in [
      '../private-report.txt',
      p.absolute('private-report.txt'),
      '../attachments-other/private-report.txt',
      '.',
      'child/../..',
    ]) {
      expect(
        () => AttachmentStoragePath.withinDirectory(root, candidate),
        throwsA(
          isA<AttachmentPathException>().having(
            (e) => e.errorCode,
            'code',
            AppErrorCode.attachmentPathInvalid,
          ),
        ),
      );
    }
    expect(lines, hasLength(5));
    expect(lines.join(), contains('event=storage.attachment_path.blocked'));
    expect(lines.join(), contains('errorCode=attachment_path_invalid'));
    expect(lines.join(), isNot(contains('private-report')));
    expect(lines.join(), isNot(contains(root)));
    expect(
      AttachmentStoragePath.withinDirectory(root, 'child/../ok.txt'),
      p.join(root, 'ok.txt'),
    );
  });
}
