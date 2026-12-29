// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_keys.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_skill_import.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';

import '../../../helpers/service_failure_logs.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';

class _Picker extends FilePickerPlatform {
  _Picker(this.file);
  final PlatformFile file;
  bool? requestedData;
  bool? requestedStream;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async {
    requestedData = withData;
    requestedStream = withReadStream;
    return FilePickerResult([file]);
  }
}

class _Transfer extends RuntimeHubSkillTransfer {
  final parsed = <Uint8List>[];

  @override
  Future<SkillPackage> parseBytes(Uint8List bytes) async {
    parsed.add(bytes);
    // Stop before review: these tests exercise admission, not the review UI.
    throw const FormatException('synthetic-invalid-package');
  }
}

void main() {
  setUp(() async => initTestPreferences());

  Future<_Picker> importFile(
    WidgetTester tester,
    PlatformFile file,
    _Transfer transfer,
  ) async {
    final picker = _Picker(file);
    final previous = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previous);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          runtimeHubSkillTransferProvider.overrideWithValue(transfer),
        ],
        child: Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              onPressed: () => showRuntimeHubSkillImport(context, ref),
              child: const Text('import fixture'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('import fixture'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.importFile)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return picker;
  }

  testWidgets('file selection requests a stream and reads it before parsing', (
    tester,
  ) async {
    final transfer = _Transfer();
    final picker = await importFile(
      tester,
      PlatformFile(
        name: 'SKILL.md',
        size: 3,
        readStream: Stream.fromIterable([
          [1],
          [2, 3],
        ]),
      ),
      transfer,
    );
    expect(picker.requestedData, isFalse);
    expect(picker.requestedStream, isTrue);
    expect(transfer.parsed.single, [1, 2, 3]);
  });

  testWidgets(
    'actual stream size is bounded even when metadata understates it',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final transfer = _Transfer();
      var chunks = 0;
      var closed = false;
      final chunk = Uint8List(1024 * 1024);
      chunk.setAll(0, [0x50, 0x4b, 0x03, 0x04]);
      Stream<List<int>> oversized() async* {
        try {
          for (var i = 0; i < 100; i++) {
            chunks++;
            yield chunk;
          }
        } finally {
          closed = true;
        }
      }

      await importFile(
        tester,
        PlatformFile(name: 'huge.zip', size: 1, readStream: oversized()),
        transfer,
      );
      expect(transfer.parsed, isEmpty);
      expect(chunks, SkillPackageIo.maxArchiveBytes ~/ chunk.length + 1);
      expect(closed, isTrue);
      expect(
        logs,
        contains(
          allOf(
            contains('event=agent.runtime_hub_skill_import.failed'),
            contains('errorCode=workspace_too_large'),
            contains('reason=too_large'),
            contains('errorRuntimeType='),
          ),
        ),
      );
    },
  );

  testWidgets('exact archive byte limit is admitted', (tester) async {
    final transfer = _Transfer();
    final zip = Uint8List(SkillPackageIo.maxArchiveBytes)
      ..setAll(0, [0x50, 0x4b, 0x03, 0x04]);
    await importFile(
      tester,
      PlatformFile(
        name: 'boundary.zip',
        size: SkillPackageIo.maxArchiveBytes,
        readStream: Stream.fromIterable([zip]),
      ),
      transfer,
    );
    expect(transfer.parsed.single.length, SkillPackageIo.maxArchiveBytes);
  });

  for (final extra in [0, 1]) {
    testWidgets('Markdown stream obeys 1 MiB boundary with extra=$extra', (
      tester,
    ) async {
      final transfer = _Transfer();
      final text = Uint8List(1048576 + extra);
      await importFile(
        tester,
        PlatformFile(
          name: 'SKILL.md',
          size: 1,
          readStream: Stream.fromIterable([
            text.sublist(0, 1),
            text.sublist(1, 3),
            text.sublist(3),
          ]),
        ),
        transfer,
      );
      expect(transfer.parsed.length, extra == 0 ? 1 : 0);
      if (extra == 0) expect(transfer.parsed.single, text);
    });
  }

  testWidgets('oversized metadata is refused without starting the stream', (
    tester,
  ) async {
    final transfer = _Transfer();
    var read = false;
    Stream<List<int>> payload() async* {
      read = true;
      yield [1];
    }

    await importFile(
      tester,
      PlatformFile(
        name: 'huge.zip',
        size: SkillPackageIo.maxArchiveBytes + 1,
        readStream: payload(),
      ),
      transfer,
    );
    expect(read, isFalse);
    expect(transfer.parsed, isEmpty);
  });

  testWidgets('stream failures are logged without private exception content', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final transfer = _Transfer();
    await importFile(
      tester,
      PlatformFile(
        name: 'SKILL.md',
        size: 1,
        readStream: Stream.error(StateError('private-failure-content')),
      ),
      transfer,
    );
    expect(transfer.parsed, isEmpty);
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_hub_skill_import.failed'),
          contains('errorRuntimeType='),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-failure-content')));
  });
}
