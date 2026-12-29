// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_display_text.dart';

void main() {
  const block = '```buttons\n[{"text":"A","send":"/pick a"}]\n```';

  test('reply previews strip wrappers before converting visuals', () {
    const source =
        'Cronjob Response: News\n(job_id: abc123)\n-------------\n\n'
        '```ui\n{"type":"stats","items":[{"label":"Count","value":"12"}]}\n```\n\n$block\n\n'
        'To stop or manage this job, send me a new message (e.g. "stop reminder News").';
    expect(hermesAssistantDisplayText(source), 'Count: 12');
  });

  test('reply previews drop rejected UI fence bodies', () {
    expect(
      hermesAssistantDisplayText('Before\n```ui\n{broken\n```'),
      'Before\n',
    );
    expect(hermesAssistantDisplayText('```news\n{broken\n```'), '');
  });

  test('strips a trailing buttons block', () {
    expect(hermesAssistantDisplayText('Pick one.\n\n$block'), 'Pick one.');
  });

  test('strips the cron wrapper and then the buttons block', () {
    const content =
        'Cronjob Response: News\n(job_id: abc123)\n-------------\n\n'
        'Story.\n\n$block\n\n'
        'To stop or manage this job, send me a new message '
        '(e.g. "stop reminder News").';
    expect(hermesAssistantDisplayText(content), 'Story.');
  });

  test('leaves ordinary text and malformed blocks alone', () {
    expect(hermesAssistantDisplayText('Just words.'), 'Just words.');
    const malformed = 'Hi\n\n```buttons\nnot json\n```';
    expect(hermesAssistantDisplayText(malformed), malformed);
  });
}
