// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

/// An OpenClaw approval whose command does not fit a prompt (4,096 scalars)
/// cannot become a deny-only card: the app requires Allow and Deny. The
/// connector sends the normal two options on a closed card showing the start.
const _capabilities = {
  'typed_text_actions',
  'typed_text_events',
  'history_gaps',
  'interactive_prompts',
};
const _allow = {'id': 'once', 'label': 'Allow Once', 'style': 'primary'};
const _deny = {'id': 'deny', 'label': 'Deny', 'style': 'danger'};
const _openClaw = AgentProfile(
  engine: AgentEngineKind.openclaw,
  state: AgentProfileState.ready,
  capabilities: AgentCapabilities.openclaw,
);

Map<String, Object?> _approvalEvent(
  String body, {
  required List<Map<String, Object?>> options,
  String state = 'open',
}) => {
  'eventId': 'prompt-event',
  'sequence': 4,
  'createdAt': 1788244496789,
  'type': 'message_created',
  'gatewayId': 'gateway-one',
  'channelId': 'channel-one',
  'messageId': 'prompt-message',
  'direction': 'hermes_to_app',
  'content': body,
  'metadata': {
    'version': 2,
    'contentKind': 'prompt',
    'textFormat': 'plain',
    'prompt': {
      'version': 1,
      'body': body,
      'promptId': 'abcdef.12345678',
      'kind': 'approval',
      'options': options,
      'state': state,
      'ownerEvidence': 'matching',
      'selectedOptionId': null,
    },
  },
};

const _head = 'This request is too long to answer here. Answer it in OpenClaw.';
const _tail =
    "You can't answer this here. Answer it in OpenClaw.\n"
    'It waits there until it is answered or expires.';

String _grouped(int value) =>
    value.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

/// The connector's closed-card body (adapter.ts `unrepresentableApprovalBody`)
/// for commands whose graphemes are single code points: a 1,000 code point
/// preview, lone surrogates as U+FFFD, then the fixed note. Counts are runes.
String _oversizedBody(String command) {
  final runes = command.runes.toList();
  final kept = min(1000, runes.length), hidden = runes.length - kept;
  final shown = String.fromCharCodes(
    runes.take(kept).map((r) => r >= 0xd800 && r <= 0xdfff ? 0xfffd : r),
  );
  return hidden > 0
      ? '$_head\n\n$shown…\n\n${_grouped(hidden)} more characters are not '
            'shown.\n$_tail'
      : '$_head\n\n$shown\n\n$_tail';
}

final _command = [
  "cat <<'EOF' > /srv/app/config.yaml",
  for (var line = 1; line <= 160; line++)
    'service_$line: { replicas: 2, image: registry.local/app:$line }',
  'EOF',
].join('\n');

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });

  test('the app refuses a one-option deny-only approval card', () {
    expect(
      () => HermesRelayEventDto.fromV2Json(
        _approvalEvent('rm -rf /tmp/x', options: [_deny]),
        effectiveCapabilities: _capabilities,
      ),
      throwsA(
        isA<HermesRelayWireException>().having(
          (error) => error.failure,
          'failure',
          HermesRelayWireFailure.invalidShape,
        ),
      ),
    );
    expect(
      isValidHermesPromptOptions(HermesPromptKind.approval, const [
        HermesPromptOption(
          id: 'deny',
          label: 'Deny',
          style: HermesPromptOptionStyle.danger,
        ),
      ]),
      isFalse,
    );
  });

  final emoji = String.fromCharCode(0x1f600);
  for (final (name, command, hidden) in [
    ('a long shell command', _command, _command.runes.length - 1000),
    ('5,000 emoji (astral)', emoji * 5000, 4000),
    (
      'a short command with a lone surrogate',
      'echo ${String.fromCharCode(0xd83d)} done',
      0,
    ),
  ]) {
    test('the connector card for $name parses as a closed card', () {
      final body = _oversizedBody(command);
      expect(body.runes.length, lessThanOrEqualTo(4096));
      expect(body.length, lessThanOrEqualTo(10000));
      if (hidden > 0) {
        expect(body, contains('\n\n${_grouped(hidden)} more characters'));
        expect(body.runes.where((r) => r == 0x2026), hasLength(1));
      } else {
        expect(body, isNot(contains('more characters')));
        expect(body, contains(String.fromCharCode(0xfffd)));
      }
      final event = HermesRelayEventDto.fromV2Json(
        _approvalEvent(
          body,
          options: [_allow, _deny],
          state: 'response_window_closed',
        ),
        effectiveCapabilities: _capabilities,
      ).toRemoteEvent();
      expect(event.prompt?.state, HermesPromptState.responseWindowClosed);
      expect(event.prompt?.body, body);
    });
  }

  for (final brightness in Brightness.values) {
    for (final view in const ['whole_card', 'phone_screen']) {
      testWidgets('oversized OpenClaw approval card ${brightness.name} $view: '
          'no option can be chosen and the note says where to answer', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
        if (view == 'whole_card') {
          // Tall enough to lay out the whole card at phone width.
          tester.view.physicalSize = const Size(412, 2400) * 2;
        }
        final boundary = GlobalKey(), screen = GlobalKey();
        final scroll = ScrollController();
        addTearDown(scroll.dispose);
        final card = RepaintBoundary(
          key: boundary,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: HermesPromptCard(
              promptLocalMessageId: 1,
              promptOwner: boundary,
              prompt: HermesPrompt(
                body: _oversizedBody(_command),
                promptId: 'abcdef.12345678',
                kind: HermesPromptKind.approval,
                options: const [
                  HermesPromptOption(
                    id: 'once',
                    label: 'Allow Once',
                    style: HermesPromptOptionStyle.primary,
                  ),
                  HermesPromptOption(
                    id: 'deny',
                    label: 'Deny',
                    style: HermesPromptOptionStyle.danger,
                  ),
                ],
                state: HermesPromptState.responseWindowClosed,
                ownerEvidence: HermesPromptOwnerEvidence.matching,
                selectedOptionId: null,
              ),
              onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.submitted,
              ),
            ),
          ),
        );
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          home: RepaintBoundary(
            key: screen,
            child: AgentIdentityScope(
              profile: _openClaw,
              name: 'OpenClaw',
              child: Scaffold(
                // Unbounded height: the card takes its own height in both views.
                body: SingleChildScrollView(controller: scroll, child: card),
              ),
            ),
          ),
        );
        if (view == 'phone_screen') {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
        await tester.pumpAndSettle();
        expect(
          find.textContaining('OpenClaw needs your approval'),
          findsWidgets,
        );
        expect(find.textContaining('Hermes'), findsNothing);
        expect(
          find.textContaining('more characters are not shown.'),
          findsOneWidget,
        );
        expect(find.textContaining(_head), findsOneWidget);
        for (final option in ['once', 'deny']) {
          final button = find.byKey(ValueKey('hermes-prompt-option-$option'));
          if (button.evaluate().isNotEmpty) {
            expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
          }
        }
        const root = String.fromEnvironment('OPENCLAW_CARD_CAPTURE_ROOT');
        if (root.isEmpty) return;
        final RenderRepaintBoundary target = tester.renderObject(
          find.byKey(view == 'whole_card' ? boundary : screen),
        );
        await tester.runAsync(() async {
          final image = await target.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final dir = Directory(root);
          await dir.create(recursive: true);
          await File(
            '${dir.path}/openclaw_oversized_approval_closed_card_'
            '${brightness.name}_${view}_412dp.png',
          ).writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      });
    }
  }
}
