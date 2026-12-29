// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/loop/browser_progress_guard.dart';

String page(int rev, {String text = 'same', int scroll = 0}) => jsonEncode({
  'doc': 'page',
  'rev': rev,
  'url': 'https://example.com/list',
  'text': '$text [ref=p${rev}_f0_e$rev]',
  'node_count': 10,
  'viewport': {'scrollY': scroll},
});

String actionState(int state, {int? before, bool progressed = true}) =>
    jsonEncode({
      'state_digest': sha256.convert(utf8.encode('state $state')).toString(),
      if (before != null)
        'pre_state_digest': sha256
            .convert(utf8.encode('state $before'))
            .toString(),
      'progressed': progressed,
      'text': 'untrusted ticker $state',
    });

void main() {
  test('phone live repeated action refusals also stop after failures', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 2; i++) {
      guard.afterCall(
        'browser_type',
        {'ref': 'e5', 'text': 'Test'},
        const ToolExecutionOutcomeView('{}', SessionToolOutcome.error),
      );
    }
    for (var i = 0; i < 3; i++) {
      final decision = guard.beforeCall('browser_type', {
        'ref': 'e5',
        'text': 'Test',
      });
      expect(decision.blocked, true);
      expect(decision.halt, i == 2);
      expect(decision.notice, contains('no progress'));
    }
  });

  test('phone empty approval strings cannot bypass a stalled action', () {
    final guard = BrowserProgressGuard();
    for (var i = 0; i < 3; i++) {
      guard.record(
        'browser_type',
        {'ref': 'e5'},
        '{}',
        SessionToolOutcome.error,
      );
    }
    for (final tokens in [
      {'draft_id': '', 'confirmation_token': ''},
      {'draft_id': 'draft', 'confirmation_token': ''},
      {'draft_id': '', 'confirmation_token': 'token'},
    ]) {
      expect(
        guard.refusal('browser_type', {'ref': 'e5', ...tokens}),
        isNotNull,
      );
    }
  });

  test('page fingerprints include active tab and tab count', () {
    String fingerprint(String tab, int count) => browserPageFingerprint(
      jsonEncode({
        ...jsonDecode(page(1)) as Map,
        'active_tab_id': tab,
        'tab_count': count,
      }),
      const {},
    )!;
    expect(fingerprint('a', 1), isNot(fingerprint('b', 1)));
    expect(fingerprint('a', 1), isNot(fingerprint('a', 2)));
  });
  test(
    'confirmed tab changes release stagnation without releasing uncertainty',
    () {
      final guard = BrowserProgressGuard();
      for (var i = 0; i < 3; i++) {
        guard.record(
          'browser_tabs',
          {'action': 'switch', 'tab_id': 'a'},
          '{"progressed":false}',
          SessionToolOutcome.ok,
        );
      }
      guard.record(
        'browser_tabs',
        {'action': 'open'},
        '{"progressed":true,"new_tab_ids":["b"]}',
        SessionToolOutcome.ok,
      );
      expect(
        guard.blocked('browser_tabs', {'action': 'close', 'tab_id': 'a'}),
        false,
      );
      guard.record(
        'browser_click',
        {'ref': 'e1'},
        '{}',
        SessionToolOutcome.unknown,
      );
      guard.record(
        'browser_tabs',
        {'action': 'switch', 'tab_id': 'b'},
        '{"progressed":true}',
        SessionToolOutcome.ok,
      );
      expect(guard.blocked('browser_click', {'ref': 'e2'}), true);
    },
  );
  String evidence(
    int state, {
    int? before,
    int y = 0,
    int count = 2,
    String doc = 'd',
    String url = 'https://example.com/',
    List<String> changed = const ['e5'],
    bool navigated = false,
  }) => jsonEncode({
    ...jsonDecode(actionState(state, before: before)) as Map<String, dynamic>,
    'doc': doc,
    'url': url,
    'viewport': {'scrollY': y},
    'interactive_node_count': count,
    'outcome': {'changed_refs': changed, 'navigated': navigated},
  });
  void refuseToggle(ToolCallGuardrailController guard) {
    for (var i = 0; i < 12; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e5'},
        ToolExecutionOutcomeView(
          evidence(i % 2, before: (i + 1) % 2),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
  }

  test(
    'round6 refused identity retries halt despite other action progress',
    () {
      final guard = ToolCallGuardrailController(hardStopEnabled: true);
      refuseToggle(guard);
      for (var i = 0; i < 5; i++) {
        expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
        final args = {'direction': 'down', 'amount': 500};
        expect(guard.beforeCall('browser_scroll', args).blocked, false);
        guard.afterCall(
          'browser_scroll',
          args,
          ToolExecutionOutcomeView(
            evidence(100 + i, y: 500 * (i + 1)),
            SessionToolOutcome.ok,
          ),
        );
      }
      expect(guard.halted, true);
    },
  );
  test('round6 full text reads cannot replace a whole-page URL hash', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 12; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e5'},
        ToolExecutionOutcomeView(
          jsonEncode({
            ...jsonDecode(evidence(i % 2, before: (i + 1) % 2))
                as Map<String, dynamic>,
            'page_url_digest': sha256
                .convert(utf8.encode('private full URL'))
                .toString(),
          }),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
    // browser_snapshot(full:true) uses the real extraction path. It has URL
    // and text, but no complete node state or private URL hash.
    guard.afterCall(
      'browser_snapshot',
      {'full': true},
      ToolExecutionOutcomeView(
        jsonEncode({'final_url': 'https://example.com/', 'text': 'Page text'}),
        SessionToolOutcome.ok,
      ),
    );
    expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
  });
  test('round5 P5e reads cannot clear revisit refusals', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    refuseToggle(guard);
    for (final args in <Map<String, Object?>>[
      {},
      {'interactive_only': true},
      {'scope_ref': 'e5'},
    ]) {
      guard.afterCall(
        'browser_snapshot',
        args,
        ToolExecutionOutcomeView(evidence(99), SessionToolOutcome.ok),
      );
      expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
    }
  });
  test('round5 P5d other progress cannot release a refused identity', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    refuseToggle(guard);
    expect(guard.beforeCall('browser_click', {'ref': 'e9'}).blocked, false);
    for (var i = 0; i < 10; i++) {
      guard.afterCall(
        'browser_scroll',
        {'direction': 'down', 'amount': i + 1},
        ToolExecutionOutcomeView(
          evidence(10 + i, y: i + 1),
          SessionToolOutcome.ok,
        ),
      );
      expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
    }
    for (var i = 0; i < 10; i++) {
      guard.afterCall(
        'browser_type',
        {'ref': 'f$i', 'text': 'new'},
        ToolExecutionOutcomeView(evidence(50 + i), SessionToolOutcome.ok),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, false);
  });
  for (final readFilter in <Map<String, Object?>>[
    {'interactive_only': true},
    {'scope_ref': 'e5'},
  ]) {
    test(
      'round5 P5e 300 toggles stay refused after filtered reads $readFilter',
      () {
        final guard = ToolCallGuardrailController(hardStopEnabled: false);
        var executed = 0;
        for (var i = 0; i < 300; i++) {
          if (guard.beforeCall('browser_click', {'ref': 'e5'}).blocked) {
            guard.afterCall(
              'browser_snapshot',
              readFilter,
              ToolExecutionOutcomeView(
                evidence(100 + i),
                SessionToolOutcome.ok,
              ),
            );
          }
          if (guard.beforeCall('browser_click', {'ref': 'e5'}).blocked) {
            continue;
          }
          executed++;
          guard.afterCall(
            'browser_click',
            {'ref': 'e5'},
            ToolExecutionOutcomeView(
              evidence(i % 2, before: (i + 1) % 2),
              SessionToolOutcome.ok,
            ),
          );
        }
        expect(executed, 7);
      },
    );
  }
  test('round5 P5d 300 toggles stay bounded despite one-pixel scrolls', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    var executed = 0, y = 0;
    for (var i = 0; i < 300; i++) {
      if (guard.beforeCall('browser_click', {'ref': 'e5'}).blocked) {
        guard.afterCall(
          'browser_scroll',
          {'direction': 'down', 'amount': 1},
          ToolExecutionOutcomeView(
            evidence(1000 + y, y: ++y),
            SessionToolOutcome.ok,
          ),
        );
      }
      if (guard.beforeCall('browser_click', {'ref': 'e5'}).blocked) continue;
      executed++;
      guard.afterCall(
        'browser_click',
        {'ref': 'e5'},
        ToolExecutionOutcomeView(
          evidence(2 * y + executed % 2),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(executed, lessThan(100));
  });
  for (final name in [
    'browser_click',
    'browser_check',
    'browser_type',
    'browser_select',
    'browser_scroll',
    'browser_press',
    'browser_navigate',
    'browser_back',
    'browser_forward',
  ]) {
    test('round5 P5d normalised $name identity ignores argument noise', () {
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      Map<String, Object?> args(int i) => {
        'ref': 'e5',
        'expect_name': 'jitter$i',
        'text': 'jitter$i',
        'checked': i.isEven,
        'direction': 'down',
        'amount': i + 1,
        'key': 'PageDown',
        'url': 'https://example.com/',
        'values': ['one'],
        'draft_id': 'd$i',
        'confirmation_token': 't$i',
      };
      for (var i = 0; i < 7; i++) {
        expect(guard.beforeCall(name, args(i)).blocked, false);
        guard.afterCall(
          name,
          args(i),
          ToolExecutionOutcomeView(
            evidence(i % 2, before: (i + 1) % 2),
            SessionToolOutcome.ok,
          ),
        );
      }
      expect(guard.beforeCall(name, args(8)).blocked, true);
      if (name == 'browser_select') {
        expect(
          guard.beforeCall(name, {
            ...args(8),
            'values': ['two'],
          }).blocked,
          false,
        );
      }
      if (name == 'browser_scroll') {
        expect(
          guard.beforeCall(name, {...args(8), 'ref': 'e9'}).blocked,
          false,
        );
      }
      if (name == 'browser_press') {
        expect(
          guard.beforeCall(name, {...args(8), 'key': 'ArrowDown'}).blocked,
          false,
        );
      }
    });
  }
  test('round5 tab metadata alone does not release a refused identity', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    refuseToggle(guard);
    for (final tab in ['a', 'b']) {
      guard.afterCall(
        'browser_snapshot',
        {},
        ToolExecutionOutcomeView(
          jsonEncode({
            ...jsonDecode(evidence(99)) as Map<String, dynamic>,
            'tab_id': tab,
          }),
          SessionToolOutcome.ok,
        ),
      );
      expect(guard.beforeCall('browser_click', {'ref': 'e5'}).blocked, true);
    }
  });
  for (final change in ['doc', 'url']) {
    test('round6 only a new URL releases a revisit refusal ($change)', () {
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      refuseToggle(guard);
      guard.afterCall(
        'browser_snapshot',
        {},
        ToolExecutionOutcomeView(
          evidence(
            99,
            doc: change == 'doc' ? 'new' : 'd',
            url: change == 'url'
                ? 'https://example.com/new'
                : 'https://example.com/',
          ),
          SessionToolOutcome.ok,
        ),
      );
      expect(
        guard.beforeCall('browser_click', {'ref': 'e5'}).blocked,
        change == 'doc',
      );
    });
  }
  test('round7 new after-states suppress the same-effect notice', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    for (var i = 0; i < 15; i++) {
      const args = {'ref': 'next'};
      expect(guard.beforeCall('browser_click', args).blocked, false);
      final after = guard.afterCall(
        'browser_click',
        args,
        ToolExecutionOutcomeView(
          evidence(i, before: i - 1),
          SessionToolOutcome.ok,
        ),
      );
      expect(after.notice ?? '', isNot(contains('same effect')));
      expect(guard.halted, false);
    }
  });

  test(
    'round5 P5c novel states remain usable without a same-effect warning',
    () {
      final guard = ToolCallGuardrailController(hardStopEnabled: true);
      var warned = false;
      for (var i = 0; i < 300; i++) {
        final args = {'ref': 'e5', 'expect_name': 'jitter$i'};
        expect(guard.beforeCall('browser_click', args).blocked, false);
        final after = guard.afterCall(
          'browser_click',
          args,
          ToolExecutionOutcomeView(
            evidence(
              i,
              before: i - 1,
              changed: i.isEven ? ['e5', 'e6'] : ['e6', 'e5'],
            ),
            SessionToolOutcome.ok,
          ),
        );
        expect(after.notice ?? '', isNot(contains('same effect')));
        warned |= after.notice?.contains('same effect') == true;
        expect(after.halt, false);
        expect(guard.halted, false);
      }
      expect(warned, false);
    },
  );
  for (final movement in ['scroll', 'nodes', 'url']) {
    test('round5 effect notice exempts forward $movement progress', () {
      final guard = ToolCallGuardrailController(hardStopEnabled: true);
      for (var i = 0; i < 15; i++) {
        const args = {'ref': 'e5'};
        expect(guard.beforeCall('browser_click', args).blocked, false);
        final after = guard.afterCall(
          'browser_click',
          args,
          ToolExecutionOutcomeView(
            evidence(
              i,
              before: i - 1,
              y: movement == 'scroll' ? i * 500 : 0,
              count: movement == 'nodes' ? i + 2 : 2,
              url: movement == 'url'
                  ? 'https://example.com/$i'
                  : 'https://example.com/',
            ),
            SessionToolOutcome.ok,
          ),
        );
        expect(after.notice?.contains('same effect') ?? false, false);
        expect(guard.halted, false);
      }
    });
  }
  for (final hardStop in [false, true]) {
    for (final scenario in [
      'C1 article',
      'C2 feed',
      'C3 pagination',
      'C4 PageDown',
    ]) {
      test('round4 $scenario progresses with the same args ($hardStop)', () {
        final guard = ToolCallGuardrailController(hardStopEnabled: hardStop);
        final name = scenario.startsWith('C1')
            ? 'browser_scroll'
            : scenario.startsWith('C4')
            ? 'browser_press'
            : 'browser_click';
        final args = <String, Object?>{
          if (name == 'browser_scroll') 'direction': 'down',
          if (name == 'browser_press') 'key': 'PageDown',
          if (name == 'browser_click') 'ref': 'e17',
        };
        for (var i = 0; i < 12; i++) {
          expect(
            guard.beforeCall(name, args).blocked,
            false,
            reason: 'call ${i + 1}',
          );
          final after = guard.afterCall(
            name,
            args,
            ToolExecutionOutcomeView(
              actionState(2 * i + 1, before: 2 * i),
              SessionToolOutcome.ok,
            ),
          );
          expect(after.halt, false);
          guard.observeCall(
            name,
            args,
            actionState(2 * i + 1),
            'c$i',
            failed: false,
          );
          if (scenario.startsWith('C3')) {
            const scroll = {'direction': 'down'};
            expect(guard.beforeCall('browser_scroll', scroll).blocked, false);
            guard.afterCall(
              'browser_scroll',
              scroll,
              ToolExecutionOutcomeView(
                actionState(2 * i + 2, before: 2 * i + 1),
                SessionToolOutcome.ok,
              ),
            );
          }
          expect(guard.halted, false);
        }
      });
    }
  }
  for (final scenario in ['C1', 'C2', 'C3', 'C4']) {
    test(
      'round4 $scenario real result shape with fresh position and nodes',
      () {
        final guard = ToolCallGuardrailController(hardStopEnabled: true);
        final name = scenario == 'C1'
            ? 'browser_scroll'
            : scenario == 'C4'
            ? 'browser_press'
            : 'browser_click';
        final args = <String, Object?>{
          if (name == 'browser_scroll') 'direction': 'down',
          if (name == 'browser_press') 'key': 'PageDown',
          if (name == 'browser_click') 'ref': 'e17',
        };
        for (var i = 0; i < 12; i++) {
          expect(guard.beforeCall(name, args).blocked, false);
          guard.afterCall(
            name,
            args,
            ToolExecutionOutcomeView(
              jsonEncode({
                'doc': 'd',
                'rev': i,
                'url': 'https://example.com/feed',
                'progressed': true,
                'targets_changed': true,
                'node_count': 40 + i,
                'text': 'new rows $i',
                'viewport': {'scrollY': scenario == 'C2' ? 0 : 600 * (i + 1)},
                'outcome': {
                  'ok': true,
                  'navigated': false,
                  'changed_refs': ['e${200 + i}'],
                },
              }),
              SessionToolOutcome.ok,
            ),
          );
          if (scenario == 'C3') {
            const scroll = {'direction': 'down'};
            expect(guard.beforeCall('browser_scroll', scroll).blocked, false);
            guard.afterCall(
              'browser_scroll',
              scroll,
              ToolExecutionOutcomeView(
                page(i, scroll: 600 * (i + 1)),
                SessionToolOutcome.ok,
              ),
            );
          }
          expect(guard.halted, false);
        }
      },
    );
  }
  test('round4 soft reminders at 8 and 12 never refuse or halt', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    const args = {'direction': 'down'};
    for (var i = 1; i <= 12; i++) {
      expect(guard.beforeCall('browser_scroll', args).blocked, false);
      final after = guard.afterCall(
        'browser_scroll',
        args,
        ToolExecutionOutcomeView(
          actionState(i, before: i - 1),
          SessionToolOutcome.ok,
        ),
      );
      if (i == 8 || i == 12) {
        expect(after.notice, contains('repeated browser_scroll $i times'));
        expect(after.notice, contains('keep going'));
      }
      expect(after.halt, false);
      expect(guard.halted, false);
    }
  });
  test('round4 argument jitter cannot hide revisited states', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    var refused = 0;
    for (var i = 0; i < 300; i++) {
      final args = {'direction': 'down', 'amount': 500 + i};
      final decision = guard.beforeCall('browser_scroll', args);
      if (decision.blocked) {
        refused++;
        continue;
      }
      guard.afterCall(
        'browser_scroll',
        args,
        ToolExecutionOutcomeView(
          actionState(i % 2, before: (i + 1) % 2),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(refused, greaterThan(290));
    expect(guard.halted, true);
  });
  test('round5 a different action state retains a repeat refusal', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 8; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e1'},
        ToolExecutionOutcomeView(actionState(i % 2), SessionToolOutcome.ok),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, true);
    guard.afterCall(
      'browser_scroll',
      {'direction': 'down'},
      ToolExecutionOutcomeView(
        actionState(99, before: 1),
        SessionToolOutcome.ok,
      ),
    );
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, true);
  });
  test('round5 a fresh read of state alone retains refusal', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 8; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e1'},
        ToolExecutionOutcomeView(actionState(i % 2), SessionToolOutcome.ok),
      );
    }
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(actionState(1), SessionToolOutcome.ok),
    );
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, true);
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(actionState(99), SessionToolOutcome.ok),
    );
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, true);
  });
  test('round4 bottom scrolling keeps the existing stall rule', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 3; i++) {
      guard.afterCall(
        'browser_scroll',
        {'direction': 'down'},
        ToolExecutionOutcomeView(
          actionState(1, before: 1, progressed: false),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(
      guard.beforeCall('browser_scroll', {'direction': 'down'}).blocked,
      true,
    );
  });

  for (final hardStop in [false, true]) {
    for (final pattern in ['toggle', 'back/forward', 'tabs', 'draft']) {
      test('round3 item2: 300 $pattern choices are bounded ($hardStop)', () {
        final guard = ToolCallGuardrailController(hardStopEnabled: hardStop);
        var blocked = 0;
        var nudged = false;
        for (var i = 0; i < 300; i++) {
          final name = switch (pattern) {
            'back/forward' => i.isEven ? 'browser_back' : 'browser_forward',
            'tabs' => 'browser_tab_switch',
            _ => 'browser_click',
          };
          final args = <String, Object?>{
            if (pattern == 'tabs') 'tab_id': i.isEven ? 'a' : 'b',
            if (name == 'browser_click') 'ref': 'toggle',
          };
          final decision = guard.beforeCall(name, args);
          if (decision.blocked) {
            blocked++;
            continue;
          }
          final result = pattern == 'draft'
              ? '{"status":"pending_confirmation","draft_id":"d$i"}'
              : actionState(i % 2, before: (i + 1) % 2);
          final after = guard.afterCall(
            name,
            args,
            ToolExecutionOutcomeView(result, SessionToolOutcome.ok),
          );
          expect(
            after.notice != null,
            i >=
                (pattern == 'draft'
                    ? 4
                    : pattern == 'back/forward' || pattern == 'tabs'
                    ? 8
                    : 5),
          );
          nudged |= after.notice != null;
        }
        expect(nudged, true);
        expect(
          blocked,
          pattern == 'draft'
              ? 294
              : pattern == 'back/forward' || pattern == 'tabs'
              ? 288
              : 293,
        );

        expect(guard.halted, hardStop);
        expect(guard.beforeCall('browser_close', {}).blocked, false);
        expect(guard.beforeCall('write_file', {}).blocked, false);
      });
    }
  }
  test(
    'round3 item2: pending approvals use the 100-step budget, not stalls',
    () {
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      for (var i = 0; i < 100; i++) {
        final args = {'ref': 'field$i'};
        expect(guard.beforeCall('browser_click', args).blocked, false);
        expect(
          guard
              .afterCall(
                'browser_click',
                args,
                const ToolExecutionOutcomeView(
                  '{"status":"needs_confirmation"}',
                  SessionToolOutcome.ok,
                ),
              )
              .notice,
          isNull,
        );
      }
      expect(guard.beforeCall('browser_snapshot', {}).blocked, true);
    },
  );
  test('round3 item2: 30 different form fields are allowed', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    for (var i = 0; i < 30; i++) {
      final args = {'ref': 'field$i', 'text': 'value$i'};
      expect(guard.beforeCall('browser_type', args).blocked, false);
      expect(
        guard
            .afterCall(
              'browser_type',
              args,
              ToolExecutionOutcomeView(
                jsonEncode({
                  'outcome': {
                    'changed_refs': ['field$i'],
                    'navigated': false,
                  },
                  'targets_changed': false,
                }),
                SessionToolOutcome.ok,
              ),
            )
            .notice,
        isNull,
      );
    }
    expect(guard.halted, false);
  });
  test('round3 item2: next pages with the same ref reach the absolute cap', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 500; i++) {
      final args = {'ref': 'next'};
      expect(guard.beforeCall('browser_click', args).blocked, false);
      guard.afterCall(
        'browser_click',
        args,
        ToolExecutionOutcomeView(
          actionState(i, before: i - 1),
          SessionToolOutcome.ok,
        ),
      );
    }
    final refusal = guard.beforeCall('browser_click', {'ref': 'next500'});
    expect(refusal.blocked, true);
    expect(refusal.notice, contains('500-call run limit'));
    expect(guard.beforeCall('browser_snapshot', {}).blocked, true);
    expect(guard.beforeCall('browser_close', {}).blocked, false);
  });
  test(
    'round3 item2: identity uses sorted nested arguments and a 20-action window',
    () {
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      for (var i = 0; i < 6; i++) {
        final args = i.isEven
            ? {
                'ref': 'e1',
                'settings': {'a': 1, 'b': 2},
              }
            : {
                'settings': {'b': 2, 'a': 1},
                'ref': 'e1',
              };
        final after = guard.afterCall(
          'browser_click',
          args,
          const ToolExecutionOutcomeView(
            '{"progressed":true}',
            SessionToolOutcome.ok,
          ),
        );
        expect(after.notice != null, i >= 4);
        if (i == 3) {
          expect(guard.beforeCall('browser_click', args).blocked, false);
        }
      }
      final args = {
        'ref': 'e1',
        'settings': {'a': 1, 'b': 2},
      };
      expect(guard.beforeCall('browser_click', args).blocked, true);
      for (var i = 0; i < 20; i++) {
        guard.afterCall(
          'browser_type',
          {'ref': 'other$i', 'text': 'x'},
          const ToolExecutionOutcomeView(
            '{"progressed":true}',
            SessionToolOutcome.ok,
          ),
        );
      }
      expect(guard.beforeCall('browser_click', args).blocked, false);
    },
  );
  for (final key in ['Space', ' ']) {
    test('round3 item3: unknown $key submission cannot be replayed', () {
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      guard.afterCall(
        'browser_press',
        {'key': key},
        const ToolExecutionOutcomeView(
          '{"timed_out":true}',
          SessionToolOutcome.unknown,
        ),
      );
      guard.afterCall(
        'browser_snapshot',
        {},
        ToolExecutionOutcomeView(page(1), SessionToolOutcome.ok),
      );
      expect(guard.beforeCall('browser_press', {'key': key}).blocked, true);
      expect(
        guard.beforeCall('browser_click', {'ref': 'submit'}).blocked,
        true,
      );
      expect(
        guard.beforeCall('browser_scroll', {'direction': 'down'}).blocked,
        false,
      );
    });
  }
  test('long reads cannot reset no-op action stalls (review 3)', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    final full = 'x' * 12000;
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(page(1, text: full), SessionToolOutcome.ok),
    );
    for (var i = 0; i < 3; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e1'},
        ToolExecutionOutcomeView(
          page(i, text: full.substring(0, 5000)),
          SessionToolOutcome.ok,
        ),
      );
      guard.afterCall(
        'browser_snapshot',
        {'offset': i, 'scope_ref': 'e$i'},
        ToolExecutionOutcomeView(page(i, text: full), SessionToolOutcome.ok),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, true);
    expect(guard.beforeCall('browser_click', {'ref': 'e42'}).blocked, false);
    expect(
      guard.beforeCall('browser_click', {
        'ref': 'e1',
        'draft_id': 'd1',
        'confirmation_token': 'approved',
      }).blocked,
      false,
    );
  });
  test('mixed action text budgets cannot manufacture progress (review 3)', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 4; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e1'},
        ToolExecutionOutcomeView(
          page(i, text: 'x' * 5000),
          SessionToolOutcome.ok,
        ),
      );
      guard.afterCall(
        'browser_back',
        {},
        ToolExecutionOutcomeView(
          page(i, text: 'x' * 12000),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, true);
    expect(guard.beforeCall('browser_back', {}).blocked, true);
  });
  test('approval requests do not consume the stall budget (review 4)', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 4; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'e1'},
        const ToolExecutionOutcomeView(
          '{"status":"needs_confirmation","draft_id":"d1"}',
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_click', {'ref': 'e1'}).blocked, false);
  });
  test('slow navigation and scroll allow recovery (review 5)', () {
    for (final name in ['browser_navigate', 'browser_scroll']) {
      final guard = ToolCallGuardrailController(hardStopEnabled: false);
      guard.afterCall(
        name,
        {},
        const ToolExecutionOutcomeView(
          '{"timed_out":true}',
          SessionToolOutcome.unknown,
        ),
      );
      expect(
        guard.beforeCall('browser_navigate', {
          'url': 'https://example.com/new',
        }).blocked,
        false,
      );
      expect(
        guard.beforeCall('browser_scroll', {'direction': 'down'}).blocked,
        false,
      );
    }
  });
  test('browser observations break other tool streaks (review 2)', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    for (var i = 0; i < 5; i++) {
      guard.observeCall(
        'terminal',
        {'command': 'status'},
        'x' * 600,
        't$i',
        failed: false,
      );
      guard.observeCall(
        'browser_click',
        {'ref': 'e$i'},
        page(i),
        'b$i',
        failed: false,
      );
    }
    expect(guard.halted, false);
    for (var i = 0; i < 3; i++) {
      guard.afterCall('browser_click', {
        'ref': 'e1',
      }, ToolExecutionOutcomeView(page(i), SessionToolOutcome.ok));
    }
    for (var i = 0; i < 5; i++) {
      guard.beforeCall('browser_click', {'ref': 'e1'});
      guard.beforeCall('write_file', {'path': 'p$i'});
    }
    expect(guard.halted, true);
  });
  test(
    'scheduled browser reads retain the general failure hard stop (review 2)',
    () {
      final guard = ToolCallGuardrailController(hardStopEnabled: true);
      for (var i = 0; i < 5; i++) {
        guard.afterCall(
          'browser_snapshot',
          {},
          const ToolExecutionOutcomeView('{}', SessionToolOutcome.error),
        );
      }
      final decision = guard.beforeCall('browser_snapshot', {});
      expect(decision.blocked, true);
      expect(decision.halt, true);
      expect(guard.halted, true);
    },
  );
  test('more than 100 progressing actions stay usable (review 9)', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 120; i++) {
      guard.afterCall(
        'browser_scroll',
        {'direction': 'down'},
        ToolExecutionOutcomeView(
          page(i, scroll: i * 500),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_scroll', {}).blocked, false);
  });
  test('revision noise and alternating no-op actions cannot evade stall', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    for (var i = 0; i < 9; i++) {
      final name = i.isEven ? 'browser_click' : 'browser_scroll';
      guard.afterCall(name, {
        'ref': 'e$i',
      }, ToolExecutionOutcomeView(page(i), SessionToolOutcome.ok));
    }
    expect(guard.beforeCall('browser_click', {'ref': 'new'}).blocked, isTrue);
  });
  test('observed rows without text prove progress, not ref renumbering', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 10; i++) {
      guard.afterCall(
        'browser_find',
        {},
        ToolExecutionOutcomeView(
          jsonEncode({
            'doc': 'page',
            'rows': [
              {'name': 'new row $i', 'ref': 'e$i'},
            ],
          }),
          SessionToolOutcome.ok,
        ),
      );
      guard.afterCall(
        'browser_click',
        {'expect_name': 'new row $i'},
        ToolExecutionOutcomeView(
          jsonEncode({
            'doc': 'page',
            'rows': [
              {'name': 'new row $i', 'ref': 'e${i + 1}'},
            ],
          }),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_scroll', {}).blocked, false);
    for (var i = 0; i < 9; i++) {
      guard.afterCall(
        'browser_click',
        {},
        ToolExecutionOutcomeView(
          jsonEncode({
            'doc': 'page',
            'rows': [
              {'name': 'same row', 'ref': 'e$i'},
            ],
          }),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_click', {}).blocked, true);
  });

  test('growing results and changed scroll remain progress', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    for (var i = 0; i < 20; i++) {
      guard.afterCall(
        'browser_scroll',
        {'direction': 'down'},
        ToolExecutionOutcomeView(
          page(i, text: 'row $i', scroll: i * 500),
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.beforeCall('browser_scroll', {}).blocked, isFalse);
  });
  test('recovery needs a fresh observation and a new strategy', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(page(1), SessionToolOutcome.ok),
    );
    for (var i = 0; i < 3; i++) {
      guard.afterCall(
        'browser_click',
        {},
        ToolExecutionOutcomeView(page(i + 2), SessionToolOutcome.ok),
      );
    }
    expect(
      guard.beforeCall('browser_scroll', {'direction': 'down'}).blocked,
      true,
    );
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(page(7), SessionToolOutcome.ok),
    );
    expect(guard.beforeCall('browser_click', {}).blocked, true);
    expect(
      guard.beforeCall('browser_scroll', {'direction': 'down'}).blocked,
      false,
    );
    expect(guard.beforeCall('write_file', {}).blocked, false);
  });

  test('a new guarded URL is a recovery observation after stale evidence', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(page(1), SessionToolOutcome.ok),
    );
    for (var i = 0; i < 3; i++) {
      guard.afterCall(
        'browser_click',
        {'ref': 'old'},
        const ToolExecutionOutcomeView(
          '{"error_type":"stale_ref"}',
          SessionToolOutcome.error,
        ),
      );
    }
    final args = {'url': 'https://example.com/different'};
    expect(guard.beforeCall('browser_navigate', args).blocked, false);
    guard.afterCall(
      'browser_navigate',
      args,
      const ToolExecutionOutcomeView('{}', SessionToolOutcome.denied),
    );
    expect(guard.beforeCall('browser_navigate', args).blocked, true);
    expect(
      guard.beforeCall('browser_navigate', {
        'url': 'https://example.com/another',
      }).blocked,
      false,
    );
  });

  test('checkpoint notes also consume the hard browser step budget', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 100; i++) {
      guard.afterCall(
        'browser_checkpoint',
        {},
        const ToolExecutionOutcomeView('{}', SessionToolOutcome.ok),
      );
    }
    expect(guard.beforeCall('browser_snapshot', {}).blocked, true);
    expect(guard.beforeCall('browser_close', {}).blocked, false);
    expect(guard.beforeCall('write_file', {}).blocked, false);
  });

  test('fresh reads do not clear an unknown submit', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    guard.afterCall(
      'browser_press',
      {'key': 'Enter'},
      const ToolExecutionOutcomeView(
        '{"timed_out":true}',
        SessionToolOutcome.unknown,
      ),
    );
    guard.afterCall(
      'browser_snapshot',
      {},
      ToolExecutionOutcomeView(page(2), SessionToolOutcome.ok),
    );
    expect(guard.beforeCall('browser_press', {'key': 'Enter'}).blocked, isTrue);
    expect(guard.beforeCall('write_file', {}).blocked, isFalse);
    expect(
      guard.beforeCall('browser_dialog', {'action': 'inspect'}).blocked,
      false,
    );
    expect(
      guard.beforeCall('browser_dialog', {'action': 'accept'}).blocked,
      true,
    );
  });
}
