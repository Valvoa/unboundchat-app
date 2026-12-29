// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_notification_preview.dart';
import 'package:unboundchat/features/chat/domain/math_preview_text.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart'
    show hermesLimitedCopyMarker;

void main() {
  test('chat-list summaries cover native and Hermes cards', () {
    expect(
      chatPreviewText(
        '```ui\n{"type":"news","title":"News","summary":"Open"}\n```',
      ),
      'News — Open',
    );
    expect(
      chatPreviewText('```news\n{"title":"News","summary":"Open"}\n```'),
      'News — Open',
    );
    expect(chatPreviewText('Before\n```news\n{broken\n```'), 'Before');
  });

  final cases =
      jsonDecode(
            File('test/fixtures/hermes_preview_cases.json').readAsStringSync(),
          )
          as List<dynamic>;
  for (final raw in cases) {
    final entry = raw as Map<String, dynamic>;
    test('shared preview: ${entry['name']}', () {
      final text = entry['content'] as String;
      final result = buildHermesNotificationPreview(
        inboundAssistant: true,
        title: 'Agent chat',
        text: text,
        markdown: true,
        promptBody: entry['kind'] == 'prompt' ? text : null,
        mediaKind: entry['kind'] == 'media' ? 'image' : null,
      );
      expect(result?.eventClass ?? 'silent', entry['expectedClass']);
      expect(result?.text, entry['expectedText']);
    });
  }

  HermesNotificationPreview? preview(
    String text, {
    bool markdown = false,
    bool inbound = true,
    String? prompt,
    String? media,
  }) => buildHermesNotificationPreview(
    inboundAssistant: inbound,
    title: 'Agent chat',
    text: text,
    markdown: markdown,
    promptBody: prompt,
    mediaKind: media,
  );
  test('cron answers notify and wrapped machinery stays silent', () {
    String wrap(String body) =>
        'Cronjob Response: Daily\n(job_id: abc)\n-------------\n\n$body'
        '\n\nTo stop or manage this job, send me a new message '
        '(e.g. "stop reminder Daily").';
    expect(preview(wrap('Hello'))?.text, 'Hello');
    expect(preview(wrap('💻 terminal()')), isNull);
    expect(preview(wrap('✅ Approved once')), isNull);
    expect(preview(wrap('Hello'), inbound: false), isNull);
    expect(preview(wrap('Hello'), prompt: 'Question')?.text, 'Question');
  });
  test('plain and markdown visible text', () {
    expect(preview(' Hello\n world ')?.text, 'Hello world');
    expect(
      preview('# **Hello** [world](https://example.com)', markdown: true)?.text,
      'Hello world',
    );
  });
  test('limits preserve code points', () {
    final p = buildHermesNotificationPreview(
      inboundAssistant: true,
      title: '😀' * 90,
      sender: '😀' * 50,
      text: '${'a' * 159}😀tail',
    );
    expect(p?.text, 'a' * 159);
    expect(p?.title.length, 80);
    expect(p?.sender.length, 40);
  });
  test(
    'normalization has a bounded Unicode prefix before scanning markdown',
    () {
      expect(preview('[' * 100000, markdown: true)?.text, '[' * 160);
      expect(preview(' ' * 1024 + 'outside the normalization budget'), isNull);
      expect(preview('prompt', prompt: '${' ' * 1023}😀tail')?.text, '😀');
      final labels = buildHermesNotificationPreview(
        inboundAssistant: true,
        title: '${' ' * 1023}😀tail',
        sender: '${' ' * 1023}😀tail',
        text: 'Visible reply',
      );
      expect(labels?.title, '😀');
      expect(labels?.sender, '😀');
    },
  );
  test(
    'ordinary markdown inside the prefix retains visible preview semantics',
    () {
      expect(
        preview(
          '> **Hello** [world](https://example.com)\n`code`',
          markdown: true,
        )?.text,
        'Hello world code',
      );
      expect(
        preview(
          'prompt',
          prompt: '**May I proceed?** [details](https://example.com)',
        )?.text,
        'May I proceed? details',
      );
    },
  );
  test('tool progress, lifecycle, outbound and empty have no preview', () {
    for (final text in [
      '💻 terminal()',
      '✅ Approved once',
      '⏳ Working — wait',
      '',
      ' \n ',
    ]) {
      expect(preview(text), isNull, reason: text);
    }
    expect(preview('my own text', inbound: false), isNull);
  });
  test('known Hermes reasoning and drafts have no preview', () {
    for (final text in [
      '💬 Checking the forecast.',
      '🔎 web_search([\'query\'])\n'
          '{"query":"forecast"}\n💬 Checking the forecast.',
      '```buttons\n[',
      '$hermesLimitedCopyMarker💬 Checking the forecast.',
    ]) {
      expect(preview(text), isNull, reason: text);
    }
  });
  test('progress does not leak into an answer preview', () {
    expect(
      preview('💬 Checking the forecast.\nThe forecast is sunny.')?.text,
      'The forecast is sunny.',
    );
  });
  test('visible action blocks and limited copies keep their preview', () {
    expect(
      preview('```buttons\n[{"text":"Continue","send":"go"}]\n```')?.text,
      'Continue',
    );
    expect(
      preview('${hermesLimitedCopyMarker}The answer.')?.text,
      'The answer.',
    );
  });
  test('needs-input and media override machinery text', () {
    for (final text in ['💻 terminal()', '✅ Approved once']) {
      expect(preview(text, prompt: 'May I proceed?')?.text, 'May I proceed?');
      expect(preview(text, media: 'image')?.mediaKind, 'image');
    }
  });
  test('needs-input and media still alert beside progress', () {
    expect(
      preview('💬 Checking the forecast.', prompt: 'May I proceed?')?.text,
      'May I proceed?',
    );
    expect(
      preview('💬 Checking the forecast.', media: 'image')?.mediaKind,
      'image',
    );
  });
  test('steps mixed with words notify with the words alone', () {
    final result = preview(
      "🔀 delegate_task(['action', 'subagent_id'])\n"
      '{"action": "stop", "subagent_id": "sa-0-0000000a"}\n'
      'Invoice EX-0000-1 is already paid.',
    );
    expect(result?.text, 'Invoice EX-0000-1 is already paid.');
  });
  test('prompt uses only its question', () {
    final p = preview('Approve? /approve /deny', prompt: 'May I proceed?');
    expect(p?.eventClass, 'needs_input');
    expect(p?.text, 'May I proceed?');
  });
  test('all media types omit text', () {
    for (final kind in ['image', 'video', 'audio', 'voice', 'document']) {
      final p = preview('private file name', media: kind);
      expect(p?.mediaKind, kind);
      expect(p?.text, isNull);
    }
  });
}
