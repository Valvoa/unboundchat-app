// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:convert';
import 'dart:ui';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:share_plus/share_plus.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/export/agent_log_export_providers.dart';
import 'package:unboundchat/services/export/agent_log_export.dart';
import 'package:unboundchat/services/export/export_service.dart';

class _ShareClient extends Mock implements SharePlus {}

class _PlatformAdapter extends Mock implements ExportPlatformAdapter {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('native mobile publisher shares ZIP with a valid tablet origin', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(720, 1480);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    registerFallbackValue(ShareParams(text: 'fallback'));
    final share = _ShareClient();
    final platform = _PlatformAdapter();
    when(() => platform.usesSaveDialog).thenReturn(false);
    when(() => share.share(any())).thenAnswer(
      (_) async => const ShareResult('test', ShareResultStatus.success),
    );
    final container = ProviderContainer(
      overrides: [
        agentLogShareClientProvider.overrideWithValue(share),
        exportPlatformAdapterProvider.overrideWithValue(platform),
      ],
    );
    addTearDown(container.dispose);
    final bytes = buildAgentLogZip({'runs': []});
    await container.read(agentLogZipPublisherProvider)(bytes, 'Agent log');
    final params =
        verify(() => share.share(captureAny())).captured.single as ShareParams;
    expect(params.subject, 'Agent log');
    expect(params.files!.single.mimeType, 'application/zip');
    expect(await params.files!.single.readAsBytes(), bytes);
    expect(params.fileNameOverrides!.single, endsWith('.zip'));
    final origin = params.sharePositionOrigin;
    expect(origin, isNotNull);
    expect(origin!.isEmpty, isFalse);
    expect(const Rect.fromLTWH(0, 0, 360, 740).contains(origin.center), isTrue);
  });
  test(
    'real preparation returns a ZIP; retired owner cannot publish it',
    () async {
      PackageInfo.setMockInitialValues(
        appName: 'UnboundChat',
        packageName: 'app.test',
        version: '1.5.170',
        buildNumber: '555',
        buildSignature: '',
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      Uint8List? published;
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          agentLogZipPublisherProvider.overrideWithValue(
            (bytes, subject) async => published = bytes,
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });
      final run = await db
          .into(db.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: 'Run',
              query: 'Question',
              status: AgentRunStatus.completed,
              resultMarkdown: const Value('Answer'),
            ),
          );
      final actions = container.read(agentLogExportActionsProvider);
      final bytes = await actions.prepare(runId: run, full: false);
      final manifest =
          jsonDecode(
                utf8.decode(
                  ZipDecoder()
                          .decodeBytes(bytes)
                          .findFile('manifest.json')!
                          .content
                      as List<int>,
                ),
              )
              as Map;
      expect(manifest['runs'][0]['query'], 'Question');
      expect(manifest['chatId'], isNull);
      expect(
        ZipDecoder().decodeBytes(bytes).files.map((f) => f.name),
        contains('trace.jsonl'),
      );
      await actions.publish(bytes, 'Agent log');
      expect(published, bytes);
      published = null;
      container.read(exportGraphGenerationProvider).invalidate();
      await expectLater(
        actions.publish(bytes, 'Agent log'),
        throwsA(isA<StaleExportOperationException>()),
      );
      expect(published, isNull);
    },
  );
}
