// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatNowProvider;
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_preview_route.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';

/// A received document: a 5.9 KB XML.
const HermesStoredMedia _xml = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
  direction: HermesMessageDirection.inbound,
  kind: HermesMediaKind.document,
  mimeType: 'application/xml',
  displayName: 'DOC_EXAMPLE_01012026_5_20260101.xml',
  state: HermesMediaAssetState.ready,
  size: 5900,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

class _Vault implements HermesMediaVaultPort {
  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      Uint8List.fromList(utf8.encode('<?xml version="1.0"?><doc/>'));

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in this fixture');
}

/// Honours the export contract the real Android picker enforces: work that
/// starts on a closed scope, or while not current, ends as `cancelled`
/// before anything native is asked (`hermes_media_picker.dart`
/// `_androidExport`). The other fixtures ignore both, which is how a save
/// that could never start went unnoticed.
class _ContractPicker implements HermesMediaPickerPort {
  final List<HermesMediaExportMode> started = [];
  final List<HermesMediaExportMode> refused = [];

  @override
  Future<HermesMediaExportResult> export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  }) async {
    if ((scope?.isClosed ?? false) || !isCurrent()) {
      refused.add(mode);
      return HermesMediaExportResult.cancelled;
    }
    started.add(mode);
    return switch (mode) {
      HermesMediaExportMode.save => HermesMediaExportResult.saved,
      HermesMediaExportMode.share => HermesMediaExportResult.shared,
      HermesMediaExportMode.view => HermesMediaExportResult.viewed,
    };
  }

  @override
  bool get canExport => true;
  @override
  bool get canSave => true;
  @override
  bool get canShare => true;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No picker action in this fixture');
}

/// The chat screen's ownership of the export scope, verbatim in shape: close
/// it while another route covers the chat, open a fresh one once it is back
/// on top (`chat_screen_surfaces.dart` `didChangeDependencies`).
class _ScreenScopeOwner extends StatefulWidget {
  const _ScreenScopeOwner({required this.entries, this.reopens = true});

  final List<HermesConversationMessage> entries;

  /// False models an owner whose scope never comes back.
  final bool reopens;

  @override
  State<_ScreenScopeOwner> createState() => _ScreenScopeOwnerState();
}

class _ScreenScopeOwnerState extends State<_ScreenScopeOwner> {
  var _scope = HermesMediaExportScope();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.of(context)?.isCurrent == false) {
      _scope.close();
    } else if (_scope.isClosed && widget.reopens) {
      _scope = HermesMediaExportScope();
    }
  }

  @override
  Widget build(BuildContext context) => HermesMessageHistory(
    messages: widget.entries.map((entry) => entry.message).toList(),
    richMessages: widget.entries,
    controller: HermesMessageHistoryController(),
    mediaEnabled: true,
    mediaExportScope: _scope,
  );
}

HermesConversationMessage _fileMessage() => HermesConversationMessage(
  message: Message(
    id: 7,
    conversationId: 3,
    content: '',
    role: MessageRole.assistant,
    status: MessageStatus.sent,
    createdAt: DateTime(2026, 9, 22, 14, 11),
    webSearchUsed: false,
    localRevision: 1,
    pendingSync: false,
    isDeleted: false,
  ),
  textFormat: HermesTextFormat.plain,
  reply: null,
  reactions: const [],
  relayBinding: null,
);

List<Override> _overrides(HermesMediaPickerPort picker) => [
  chatNowProvider.overrideWithValue(DateTime(2026, 9, 22, 15)),
  hermesMediaVaultProvider.overrideWithValue(_Vault()),
  hermesMediaPickerProvider.overrideWithValue(picker),
  hermesMessageMediaProvider.overrideWith((ref, id) => Stream.value(_xml)),
  hermesMarkMediaPlayedProvider.overrideWithValue((version) async {}),
];

Widget _app(
  HermesMediaPickerPort picker, {
  required bool screenScope,
  bool reopens = true,
}) => createTestApp(
  overrides: _overrides(picker),
  child: MediaQuery(
    data: const MediaQueryData(size: Size(412, 892), disableAnimations: true),
    child: Scaffold(
      body: screenScope
          ? _ScreenScopeOwner(entries: [_fileMessage()], reopens: reopens)
          : HermesMessageHistory(
              messages: [_fileMessage().message],
              richMessages: [_fileMessage()],
              controller: HermesMessageHistoryController(),
              mediaEnabled: true,
            ),
    ),
  ),
);

final Finder _card = find.byKey(const ValueKey('hermes-media-file-7'));

Future<void> _tapCard(WidgetTester tester) async {
  final gesture = await tester.startGesture(tester.getCenter(_card));
  await tester.pump(const Duration(milliseconds: 40));
  await tester.pump(const Duration(milliseconds: 40));
  await gesture.up();
  await tester.pumpAndSettle();
}

void main() {
  setUp(initTestPreferences);

  for (final screenScope in [true, false]) {
    final owner = screenScope ? 'the screen' : 'the bubble';
    group('with the export scope owned by $owner', () {
      testWidgets('Save from the long-press menu really starts and confirms', (
        tester,
      ) async {
        final picker = _ContractPicker();
        await tester.pumpWidget(_app(picker, screenScope: screenScope));
        await tester.pumpAndSettle();

        await tester.longPress(_card);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save to device'));
        await tester.pumpAndSettle();

        expect(picker.refused, isEmpty);
        expect(picker.started, [HermesMediaExportMode.save]);
        expect(find.text('File saved'), findsOneWidget);
      });

      testWidgets('Share from the long-press menu really starts', (
        tester,
      ) async {
        final picker = _ContractPicker();
        await tester.pumpWidget(_app(picker, screenScope: screenScope));
        await tester.pumpAndSettle();

        await tester.longPress(_card);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Share'));
        await tester.pumpAndSettle();

        expect(picker.refused, isEmpty);
        expect(picker.started, [HermesMediaExportMode.share]);
      });

      testWidgets('Save from the XML preview really starts and confirms', (
        tester,
      ) async {
        final picker = _ContractPicker();
        await tester.pumpWidget(_app(picker, screenScope: screenScope));
        await tester.pumpAndSettle();

        await _tapCard(tester);
        expect(find.byType(HermesMediaPreviewRoute), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('media-preview-save')));
        await tester.pumpAndSettle();

        expect(find.byType(HermesMediaPreviewRoute), findsNothing);
        expect(picker.refused, isEmpty);
        expect(picker.started, [HermesMediaExportMode.save]);
        expect(find.text('File saved'), findsOneWidget);
      });

      testWidgets('Share from the XML preview really starts', (tester) async {
        final picker = _ContractPicker();
        await tester.pumpWidget(_app(picker, screenScope: screenScope));
        await tester.pumpAndSettle();

        await _tapCard(tester);
        await tester.tap(find.byKey(const ValueKey('media-preview-share')));
        await tester.pumpAndSettle();

        expect(picker.refused, isEmpty);
        expect(picker.started, [HermesMediaExportMode.share]);
      });

      testWidgets('Open with from the preview reaches the other app', (
        tester,
      ) async {
        final picker = _ContractPicker();
        await tester.pumpWidget(_app(picker, screenScope: screenScope));
        await tester.pumpAndSettle();

        await _tapCard(tester);
        await tester.tap(find.byKey(const ValueKey('media-preview-open-with')));
        await tester.pumpAndSettle();

        expect(picker.refused, isEmpty);
        expect(picker.started, [HermesMediaExportMode.view]);
      });
    });
  }

  testWidgets('an export that cannot start says so instead of doing nothing', (
    tester,
  ) async {
    final picker = _ContractPicker();
    await tester.pumpWidget(_app(picker, screenScope: true, reopens: false));
    await tester.pumpAndSettle();

    await tester.longPress(_card);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();

    expect(picker.started, isEmpty);
    expect(
      find.text(
        "The save couldn't be confirmed — the file may be missing or "
        'incomplete.',
      ),
      findsOneWidget,
    );
  });
}
