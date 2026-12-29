// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_diagram_render_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';

const _svgA =
    '<svg xmlns="http://www.w3.org/2000/svg" width="10" '
    'height="10"><rect width="5" height="5"/></svg>';
const _svgB =
    '<svg xmlns="http://www.w3.org/2000/svg" width="20" '
    'height="20"><circle cx="5" cy="5" r="3"/></svg>';

class _ControlledDiagramRenderer extends ChatDiagramRenderController {
  _ControlledDiagramRenderer(super.ref);

  final requests = <Completer<String>>[];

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
  }) {
    final request = Completer<String>();
    requests.add(request);
    return request.future;
  }

  @override
  String processSvg(String rawSvg, {required ChatDiagramColors colors}) =>
      rawSvg;
}

void main() {
  late List<String> logs;

  setUp(() async {
    await initTestPreferences();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final outcome in [
    'success',
    'confirmed failure',
    'unexpected failure',
    'success after current failure',
  ]) {
    testWidgets('late $outcome cannot replace the current diagram', (
      tester,
    ) async {
      late _ControlledDiagramRenderer renderer;
      late StateSetter update;
      var code = 'graph TD; A-->A';
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatDiagramRenderControllerProvider.overrideWith(
              (ref) => renderer = _ControlledDiagramRenderer(ref),
            ),
          ],
          child: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Scaffold(
                body: DiagramBlockWidget(
                  code: code,
                  type: DiagramType.mermaid,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              );
            },
          ),
        ),
      );
      update(() => code = 'graph TD; B-->B');
      await tester.pump();
      expect(renderer.requests, hasLength(2));
      if (outcome == 'success after current failure') {
        renderer.requests[1].completeError(
          const ChatDiagramRenderException(
            'private current diagram',
            type: DiagramRenderFailureType.upstreamRejected,
          ),
        );
        await tester.pump();
        renderer.requests[0].complete(_svgA);
        await tester.pump();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(Scaffold)),
        )!;
        expect(find.text(l10n.diagramError), findsOneWidget);
        expect(find.byType(SvgPicture), findsNothing);
        expect(find.byTooltip(l10n.diagramExport), findsNothing);
        expect(
          logs.any(
            (line) => line.contains(
              'event=${LogEvents.chatDiagramMermaidRenderFailed.id}',
            ),
          ),
          isTrue,
        );
        expect(logs.join('\n'), isNot(contains('private current diagram')));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        return;
      }
      renderer.requests[1].complete(_svgB);
      await tester.pump();
      expect(
        tester.widget<SvgPicture>(find.byType(SvgPicture)).bytesLoader,
        const SvgStringLoader(_svgB),
      );

      switch (outcome) {
        case 'success':
          renderer.requests[0].complete(_svgA);
        case 'confirmed failure':
          renderer.requests[0].completeError(
            const ChatDiagramRenderException(
              'private stale diagram',
              type: DiagramRenderFailureType.upstreamRejected,
            ),
          );
        case 'unexpected failure':
          renderer.requests[0].completeError(
            StateError('private stale diagram'),
          );
      }
      await tester.pump();
      final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
      if (outcome != 'success') {
        final event = outcome == 'confirmed failure'
            ? LogEvents.chatDiagramMermaidRenderFailed
            : LogEvents.chatDiagramUnexpectedRenderFailed;
        expect(logs.any((line) => line.contains('event=${event.id}')), isTrue);
        expect(logs.join('\n'), isNot(contains('private stale diagram')));
      }
      expect(find.text(l10n.diagramError), findsNothing);
      expect(
        tester.widget<SvgPicture>(find.byType(SvgPicture)).bytesLoader,
        const SvgStringLoader(_svgB),
      );
      expect(find.byTooltip(l10n.diagramExport), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  for (final deferred in [false, true]) {
    testWidgets('obsolete SVG display failure is fenced deferred=$deferred', (
      tester,
    ) async {
      late StateSetter update;
      var code = _svgA;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatDiagramRenderControllerProvider.overrideWith(
              _ControlledDiagramRenderer.new,
            ),
          ],
          child: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Scaffold(
                body: DiagramBlockWidget(
                  code: code,
                  type: DiagramType.svg,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              );
            },
          ),
        ),
      );
      final oldPicture = tester.widget<SvgPicture>(find.byType(SvgPicture));
      final context = tester.element(find.byType(DiagramBlockWidget));
      void failOldPicture() => oldPicture.errorBuilder!(
        context,
        StateError('private obsolete SVG'),
        StackTrace.current,
      );
      if (deferred) failOldPicture();
      update(() => code = _svgB);
      await tester.pump();
      if (!deferred) failOldPicture();
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<SvgPicture>(find.byType(SvgPicture)).bytesLoader,
        const SvgStringLoader(_svgB),
      );
      expect(logs.join('\n'), isNot(contains('private obsolete SVG')));
      expect(
        logs.any(
          (line) => line.contains(
            'event=${LogEvents.chatDiagramSvgDisplayFailed.id}',
          ),
        ),
        deferred,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
