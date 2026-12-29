// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';

void main() {
  for (final hardStop in [false, true]) {
    test('cross-tool attachment failures stop at three ($hardStop)', () {
      final guard = ToolCallGuardrailController(hardStopEnabled: hardStop);
      const path = '/chat/scan.pdf';
      ToolGuardrailDecision? decision;
      for (final (name, args) in <(String, Map<String, Object?>)>[
        ('ocr_extract', {'path': path}),
        ('vision_analyze', {'image_url': path, 'question': 'read'}),
        (
          'execute_code',
          {'code': 'return await tools.read_file({path:"$path"});'},
        ),
      ]) {
        decision = guard.afterCall(
          name,
          args,
          const ToolExecutionOutcomeView(
            '{"error":"unreadable"}',
            SessionToolOutcome.error,
          ),
        );
        // Bookkeeping is not progress reading this attachment.
        guard.afterCall(
          'todo',
          const {},
          const ToolExecutionOutcomeView('{}', SessionToolOutcome.ok),
        );
      }
      expect(guard.halted, true);
      expect(decision!.notice, contains('attachment'));
      expect(decision.halt, true);
      expect(guard.beforeCall('pdf_read', {'path': path}).blocked, true);
    });
  }

  test('code failure envelopes count even when kernel dispatch succeeds', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var attempt = 0; attempt < 3; attempt++) {
      guard.afterCall(
        'execute_code',
        {
          'code':
              'const attempt=$attempt; return tools.read_file({path:"/chat/scan.pdf"});',
        },
        const ToolExecutionOutcomeView(
          '{"ok":false,"error":"no bytes"}',
          SessionToolOutcome.ok,
        ),
      );
    }
    expect(guard.halted, true);
  });

  test('readable text clears only its own source budget', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    const failure = ToolExecutionOutcomeView('{}', SessionToolOutcome.error);
    for (final path in ['/chat/a.pdf', '/chat/b.pdf']) {
      guard.afterCall('ocr_extract', {'path': path}, failure);
      guard.afterCall('vision_analyze', {'image_url': path}, failure);
    }
    guard.afterCall(
      'ocr_extract',
      const {'path': '/chat/a.pdf'},
      const ToolExecutionOutcomeView(
        '{"text":"page text"}',
        SessionToolOutcome.ok,
      ),
    );
    guard.afterCall('pdf_read', const {'path': '/chat/a.pdf'}, failure);
    expect(guard.halted, false);
    guard.afterCall('read_file', const {'path': '/chat/b.pdf'}, failure);
    expect(guard.halted, true);
  });

  test('a delivered vision image clears its source budget', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    const args = {'path': '/chat/page.png'};
    const failure = ToolExecutionOutcomeView('{}', SessionToolOutcome.error);
    guard.afterCall('ocr_extract', args, failure);
    guard.afterCall('read_file', args, failure);
    guard.afterCall(
      'vision_analyze',
      const {'image_url': '/chat/page.png'},
      const ToolExecutionOutcomeView(
        '{"image_paths":["/chat/.images/page.png"]}',
        SessionToolOutcome.ok,
      ),
    );
    guard.afterCall('ocr_extract', args, failure);
    expect(guard.halted, false);
  });

  test('empty completed OCR still spends the same source budget', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    const args = {'path': '/chat/scan.pdf'};
    const failure = ToolExecutionOutcomeView('{}', SessionToolOutcome.error);
    guard.afterCall('pdf_read', args, failure);
    guard.afterCall(
      'ocr_extract',
      args,
      const ToolExecutionOutcomeView(
        '{"ocr_status":"extracted","text":"","tables":[],"charts":[]}',
        SessionToolOutcome.ok,
      ),
    );
    guard.afterCall('read_file', args, failure);
    expect(guard.halted, true);
  });

  test('useful OCR structures clear the source budget without plain text', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    const args = {'path': '/chat/scan.pdf'};
    const failure = ToolExecutionOutcomeView('{}', SessionToolOutcome.error);
    guard.afterCall('pdf_read', args, failure);
    guard.afterCall('read_file', args, failure);
    guard.afterCall(
      'ocr_extract',
      args,
      const ToolExecutionOutcomeView(
        '{"ocr_status":"extracted","text":"","tables":[{"headers":["Alpha"]}],"charts":[]}',
        SessionToolOutcome.ok,
      ),
    );
    guard.afterCall('read_file', args, failure);
    expect(guard.halted, false);
  });

  test('unknown partial text cannot count as a successful read', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    const args = {'path': '/chat/scan.pdf'};
    const failure = ToolExecutionOutcomeView('{}', SessionToolOutcome.error);
    guard.afterCall('ocr_extract', args, failure);
    guard.afterCall('read_file', args, failure);
    guard.afterCall(
      'pdf_read',
      args,
      const ToolExecutionOutcomeView(
        '{"text":"unconfirmed partial text"}',
        SessionToolOutcome.unknown,
      ),
    );
    guard.afterCall('read_file', args, failure);
    expect(guard.halted, true);
  });

  test('timeouts stay unknown and do not spend the failure budget', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    for (var i = 0; i < 3; i++) {
      guard.afterCall(
        'execute_code',
        const {'code': 'return "/chat/a.pdf";'},
        const ToolExecutionOutcomeView(
          '{"ok":false,"timed_out":true}',
          SessionToolOutcome.unknown,
        ),
      );
    }
    expect(guard.halted, false);
  });

  for (final tool in ['pdf_read', 'ocr_extract']) {
    for (final hardStop in [false, true]) {
      test(
        '$tool stops three failures despite code progress (hardStop=$hardStop)',
        () {
          final guard = ToolCallGuardrailController(hardStopEnabled: hardStop);
          const args = {'path': '/chat/proof.pdf'};
          for (var i = 0; i < 3; i++) {
            expect(guard.beforeCall(tool, args).blocked, false);
            guard.afterCall(
              tool,
              args,
              const ToolExecutionOutcomeView(
                '{"error_type":"pdf_unreadable"}',
                SessionToolOutcome.error,
              ),
            );
            if (i < 2) {
              guard.afterCall(
                'execute_code',
                const {},
                const ToolExecutionOutcomeView('{}', SessionToolOutcome.ok),
              );
            }
          }
          expect(guard.halted, true);
          expect(guard.beforeCall(tool, args).blocked, true);
        },
      );
    }
    test(
      '$tool stops three failures with changed arguments in a live turn',
      () {
        final guard = ToolCallGuardrailController(hardStopEnabled: false);
        for (var i = 0; i < 3; i++) {
          guard.afterCall(
            tool,
            {'path': '/chat/proof.pdf', 'page': i + 1},
            const ToolExecutionOutcomeView(
              '{"error_type":"pdf_unreadable"}',
              SessionToolOutcome.error,
            ),
          );
        }
        expect(guard.halted, true);
      },
    );
  }
}
