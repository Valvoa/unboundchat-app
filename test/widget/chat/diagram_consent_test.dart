// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/services/diagram/diagram_cache_service.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';

const _svg =
    '<svg xmlns="http://www.w3.org/2000/svg" width="10" '
    'height="10"><rect width="5" height="5"/></svg>';

class _Cache extends DiagramCacheService {
  final entries = <String, String>{};
  final pending = <String, Completer<String?>>{};

  @override
  Future<String?> get(bool isDark, String code) async =>
      pending[code] == null ? entries[code] : await pending[code]!.future;

  @override
  Future<void> put(bool isDark, String code, String svgContent) async {
    entries[code] = svgContent;
  }
}

class _Renderer extends DiagramRenderService {
  _Renderer(_Cache cache) : super(cache: cache);
  final requests = <String>[];
  int failuresRemaining = 0;
  Completer<String>? pending;

  @override
  Future<String> fetchMermaidSvg(String code, {bool isDark = false}) async {
    requests.add(code);
    if (pending != null) return pending!.future;
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw DiagramRenderException(
        'private diagram sentinel',
        type: DiagramRenderFailureType.upstreamRejected,
      );
    }
    return _svg;
  }
}

void main() {
  late List<String> logs;
  setUp(() async {
    await initTestPreferences();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets(
    'ordinary chat waits for exact-source consent and preserves copy',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final cache = _Cache();
      final renderer = _Renderer(cache);
      late StateSetter update;
      var code = 'graph TD; Private-->A';
      await tester.pumpWidget(
        createTestApp(
          overrides: [diagramRenderServiceProvider.overrideWithValue(renderer)],
          child: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Scaffold(
                body: SingleChildScrollView(
                  child: TextBubble.content(
                    content: '```mermaid\n$code\n```',
                    isUser: false,
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(renderer.requests, isEmpty);
      expect(find.byType(CodeBubble), findsOneWidget);
      expect(find.byType(SvgPicture), findsNothing);
      expect(find.text('Show diagram'), findsOneWidget);
      expect(
        find.text('Draws on mermaid.ink. The diagram text is sent there.'),
        findsOneWidget,
      );

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.tap(find.byKey(const ValueKey('chat-code-copy-mermaid')));
      await tester.pump();
      expect(copied, startsWith(code));

      final consent = find.bySemanticsLabel(
        'Show diagram: Draws on mermaid.ink. The diagram text is sent there.',
      );
      expect(consent, findsOneWidget);
      final node = tester.getSemantics(consent);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(renderer.requests, hasLength(1));
      expect(find.byType(SvgPicture), findsOneWidget);

      update(() => code = 'graph TD; Private-->B');
      await tester.pumpAndSettle();
      expect(renderer.requests, hasLength(1));
      expect(find.byType(CodeBubble), findsOneWidget);
      expect(find.byType(SvgPicture), findsNothing);
      await tester.tap(find.text('Show diagram'));
      await tester.pumpAndSettle();
      expect(renderer.requests, hasLength(2));
      expect(renderer.requests.last, contains('Private-->B'));
      semantics.dispose();
    },
  );

  testWidgets('cached diagram renders without a render-service request', (
    tester,
  ) async {
    final cache = _Cache()..entries['graph TD; Cached-->A\n'] = _svg;
    final renderer = _Renderer(cache);
    await tester.pumpWidget(
      createTestApp(
        overrides: [diagramRenderServiceProvider.overrideWithValue(renderer)],
        child: const Scaffold(
          body: TextBubble.content(
            content: '```mermaid\ngraph TD; Cached-->A\n```',
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(renderer.requests, isEmpty);
    expect(find.byType(SvgPicture), findsOneWidget);
    expect(find.text('Show diagram'), findsNothing);
  });

  testWidgets('failed consented render keeps failure logs and consent retry', (
    tester,
  ) async {
    final renderer = _Renderer(_Cache())..failuresRemaining = 1;
    await tester.pumpWidget(
      createTestApp(
        overrides: [diagramRenderServiceProvider.overrideWithValue(renderer)],
        child: const Scaffold(
          body: SingleChildScrollView(
            child: TextBubble.content(
              content: '```mermaid\ngraph TD; Private-->A\n```',
              isUser: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(renderer.requests, isEmpty);
    await tester.tap(find.text('Show diagram'));
    await tester.pumpAndSettle();
    expect(renderer.requests, hasLength(1));
    expect(find.text('Failed to render diagram'), findsOneWidget);
    expect(find.text('Show diagram'), findsOneWidget);
    expect(
      logs.join('\n'),
      contains('event=${LogEvents.chatDiagramMermaidRenderFailed.id}'),
    );
    expect(logs.join('\n'), isNot(contains('private diagram sentinel')));
    await tester.tap(find.text('Show diagram'));
    await tester.pumpAndSettle();
    expect(renderer.requests, hasLength(2));
    expect(find.byType(SvgPicture), findsOneWidget);
    expect(find.text('Failed to render diagram'), findsNothing);
    expect(logs.join('\n'), contains('phase=consent_granted'));
    expect(logs.join('\n'), contains('phase=ok'));
  });

  testWidgets('session consent survives remount for only the exact source', (
    tester,
  ) async {
    final renderer = _Renderer(_Cache());
    late StateSetter update;
    var visible = true;
    var code = 'graph TD; Private-->A';
    await tester.pumpWidget(
      createTestApp(
        overrides: [diagramRenderServiceProvider.overrideWithValue(renderer)],
        child: StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return Scaffold(
              body: visible
                  ? DiagramBlockWidget(
                      code: code,
                      type: DiagramType.mermaid,
                      colorScheme: Theme.of(context).colorScheme,
                    )
                  : const SizedBox.shrink(),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show diagram'));
    await tester.pumpAndSettle();
    expect(renderer.requests, hasLength(1));
    update(() => visible = false);
    await tester.pump();
    update(() => visible = true);
    await tester.pumpAndSettle();
    expect(renderer.requests, hasLength(2));
    expect(find.byType(SvgPicture), findsOneWidget);
    update(() => code += ' ');
    await tester.pumpAndSettle();
    expect(renderer.requests, hasLength(2));
    expect(find.text('Show diagram'), findsOneWidget);
  });

  testWidgets('obsolete cache lookup cannot disclose or display old source', (
    tester,
  ) async {
    final cache = _Cache();
    final oldLookup = Completer<String?>();
    cache.pending['graph TD; A-->A'] = oldLookup;
    final renderer = _Renderer(cache)..grantConsent('graph TD; A-->A');
    late StateSetter update;
    var code = 'graph TD; A-->A';
    await tester.pumpWidget(
      createTestApp(
        overrides: [diagramRenderServiceProvider.overrideWithValue(renderer)],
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
    await tester.pumpAndSettle();
    oldLookup.complete(null);
    await tester.pumpAndSettle();
    expect(renderer.requests, isEmpty);
    expect(find.byType(SvgPicture), findsNothing);
    expect(find.text('Show diagram'), findsOneWidget);
  });

  for (final cachedLookup in [true, false]) {
    testWidgets('Mermaid timeout remains unknown cache=$cachedLookup', (
      tester,
    ) async {
      final cache = _Cache();
      final lookup = Completer<String?>();
      const code = 'graph TD; Private-->A';
      if (cachedLookup) cache.pending[code] = lookup;
      final renderer = _Renderer(cache);
      if (!cachedLookup) renderer.pending = Completer<String>();
      await tester.pumpWidget(
        createTestApp(
          overrides: [diagramRenderServiceProvider.overrideWithValue(renderer)],
          child: Builder(
            builder: (context) => Scaffold(
              body: SingleChildScrollView(
                child: DiagramBlockWidget(
                  code: code,
                  type: DiagramType.mermaid,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (!cachedLookup) {
        await tester.tap(find.text('Show diagram'));
        await tester.pump();
      }
      await tester.pump(
        (cachedLookup
                ? InteractionBudgets.storage
                : InteractionBudgets.network) +
            const Duration(seconds: 1),
      );
      await tester.pumpAndSettle();
      expect(renderer.requests, hasLength(cachedLookup ? 0 : 1));
      expect(find.text('Failed to render diagram'), findsOneWidget);
      expect(find.text('Show diagram'), findsOneWidget);
      expect(
        logs.join('\n'),
        contains('event=${LogEvents.performanceBoundedOperationTimedOut.id}'),
      );
      expect(
        logs.join('\n'),
        isNot(
          contains('event=${LogEvents.chatDiagramUnexpectedRenderFailed.id}'),
        ),
      );
      if (cachedLookup) {
        lookup.complete(_svg);
      } else {
        renderer.pending!.complete(_svg);
      }
      await tester.pumpAndSettle();
      expect(find.text('Failed to render diagram'), findsOneWidget);
      expect(find.byType(SvgPicture), findsNothing);
    });
  }
}
