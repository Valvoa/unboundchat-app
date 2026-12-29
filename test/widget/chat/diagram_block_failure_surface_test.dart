// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_diagram_render_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';

enum _FailureMode {
  inlineParser,
  mermaidConfirmed,
  mermaidOutcomeUnknown,
  mermaidUnexpected,
  svgDisplay,
}

final class _FailureDiagramController extends ChatDiagramRenderController {
  _FailureDiagramController(super.ref, this.mode);

  final _FailureMode mode;

  @override
  String processSvg(String rawSvg, {required ChatDiagramColors colors}) {
    if (mode == _FailureMode.inlineParser) {
      throw const ChatDiagramRenderException(
        'private_diagram_content',
        type: DiagramRenderFailureType.processingFailure,
      );
    }
    if (mode == _FailureMode.svgDisplay) {
      return 'not an SVG document';
    }
    return rawSvg;
  }

  // These tests exercise already-authorized rendering outcomes.
  @override
  bool hasConsent(String code) => true;

  @override
  Future<String?> cachedMermaid(
    String code, {
    required bool isDark,
    required ChatDiagramColors colors,
  }) async => null;

  @override
  Future<String> renderMermaid(
    String code, {
    required bool isDark,
    required ChatDiagramColors colors,
  }) async {
    if (mode == _FailureMode.mermaidConfirmed) {
      throw const ChatDiagramRenderException(
        'private_diagram_content',
        type: DiagramRenderFailureType.upstreamRejected,
      );
    }
    if (mode == _FailureMode.mermaidOutcomeUnknown) {
      throw const ChatDiagramRenderException(
        'private_diagram_content',
        type: DiagramRenderFailureType.transportOutcomeUnknown,
      );
    }
    throw StateError('private diagram runtime detail');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets(
    'confirmed, unknown, parser, and display failures use one localized surface',
    (tester) async {
      Future<AppLocalizations> pumpFailure(
        _FailureMode mode,
        DiagramType type,
      ) async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              chatDiagramRenderControllerProvider.overrideWith(
                (ref) => _FailureDiagramController(ref, mode),
              ),
            ],
            child: Builder(
              builder: (context) => Scaffold(
                body: DiagramBlockWidget(
                  code: type == DiagramType.svg
                      ? '<svg>private model diagram</svg>'
                      : 'graph TD; Private-->Diagram',
                  type: type,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        return AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
      }

      void expectFailure(AppLocalizations l10n, LogEvent event) {
        expect(find.text(l10n.diagramError), findsOneWidget);
        expect(logLines.join('\n'), isNot(contains('private_diagram_content')));
        expect(find.textContaining('ChatDiagramRenderException'), findsNothing);
        expect(find.textContaining('StateError'), findsNothing);
        expect(find.text('SVG rendering failed'), findsNothing);
        expect(
          logLines.any((line) => line.contains('event=${event.id}')),
          isTrue,
        );
      }

      var l10n = await pumpFailure(_FailureMode.inlineParser, DiagramType.svg);
      expectFailure(l10n, LogEvents.chatDiagramInlineProcessFailed);

      l10n = await pumpFailure(
        _FailureMode.mermaidConfirmed,
        DiagramType.mermaid,
      );
      expectFailure(l10n, LogEvents.chatDiagramMermaidRenderFailed);

      l10n = await pumpFailure(
        _FailureMode.mermaidOutcomeUnknown,
        DiagramType.mermaid,
      );
      expectFailure(l10n, LogEvents.chatDiagramMermaidRenderFailed);

      l10n = await pumpFailure(
        _FailureMode.mermaidUnexpected,
        DiagramType.mermaid,
      );
      expectFailure(l10n, LogEvents.chatDiagramUnexpectedRenderFailed);

      l10n = await pumpFailure(_FailureMode.svgDisplay, DiagramType.svg);
      expectFailure(l10n, LogEvents.chatDiagramSvgDisplayFailed);
    },
  );
}
