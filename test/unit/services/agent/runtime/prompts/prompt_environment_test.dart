// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/prompts/prompt_environment.dart';

void main() {
  group('timestamp line (Hermes _timestamp_line)', () {
    test('same day renders one byte-stable line with zone bits', () {
      final clock = PromptClock(
        now: DateTime(2026, 9, 7, 23, 59),
        sessionStart: DateTime(2026, 9, 7, 8, 5),
        utcOffset: const Duration(hours: 2),
        ianaZone: 'Europe/Zagreb',
        zoneAbbreviation: 'CEST',
      );
      expect(
        buildTimestampLine(clock),
        'Conversation started: Monday, September 07, 2026 '
        '(Europe/Zagreb, CEST, UTC+02:00)',
      );
      // A later clock on the same day must not change a byte.
      final later = PromptClock(
        now: DateTime(2026, 9, 7, 8, 6),
        sessionStart: clock.sessionStart,
        utcOffset: clock.utcOffset,
        ianaZone: clock.ianaZone,
        zoneAbbreviation: clock.zoneAbbreviation,
      );
      expect(buildTimestampLine(later), buildTimestampLine(clock));
    });

    test('a rebuild on a later day adds the Hermes "as of" line', () {
      final clock = PromptClock(
        now: DateTime(2026, 9, 27, 10),
        sessionStart: DateTime(2026, 9, 25, 22),
        utcOffset: const Duration(hours: -4),
        ianaZone: 'America/New_York',
        zoneAbbreviation: 'EDT',
      );
      expect(
        buildTimestampLine(clock),
        'Conversation started: Friday, September 25, 2026 '
        '(America/New_York, EDT, UTC-04:00)\n'
        "Today's date (as of the last context rebuild): Sunday, September "
        '27, 2026 — trust this over the start date for what day it is now; '
        'query tools for exact time.',
      );
    });

    test('abbreviation equal to the IANA key is not repeated; trailers', () {
      final clock = PromptClock(
        now: DateTime(2026, 1, 1),
        sessionStart: DateTime(2026, 1, 1),
        utcOffset: Duration.zero,
        ianaZone: 'UTC',
        zoneAbbreviation: 'UTC',
      );
      expect(
        buildTimestampLine(
          clock,
          model: 'openai/gpt-5.4',
          provider: 'openrouter',
        ),
        'Conversation started: Thursday, January 01, 2026 (UTC, UTC+00:00)\n'
        'Model: openai/gpt-5.4\n'
        'Provider: openrouter',
      );
    });

    test('half-hour offsets format like Python %z', () {
      final clock = PromptClock(
        now: DateTime(2026, 3, 4),
        sessionStart: DateTime(2026, 3, 4),
        utcOffset: const Duration(hours: 5, minutes: 30),
      );
      expect(
        buildTimestampLine(clock),
        'Conversation started: Wednesday, March 04, 2026 (UTC+05:30)',
      );
    });
  });

  group('runtime environment block', () {
    test('no SSH computer: no terminal, mounts, permission mode', () {
      final block = buildRuntimeEnvironmentBlock(
        const RuntimeEnvironmentFacts(
          operatingSystem: 'Android 15',
          deviceClass: PromptDeviceClass.phone,
          permissionMode: PromptPermissionMode.semiAutonomous,
          appVersion: '1.5.141',
        ),
      );
      expect(block, startsWith('$runtimeEnvironmentHeading\n\n'));
      expect(block, endsWith('\n\n$runtimeEnvironmentEnd'));
      expect(
        block,
        contains('App: UnboundChat 1.5.141 on Android 15 (phone).'),
      );
      expect(block, contains('There is no local terminal or shell'));
      expect(block, contains('No SSH computer is granted to this chat'));
      expect(block, isNot(contains('/project')));
      expect(block, contains('Permission mode: Semi-autonomous'));
      expect(block, contains('`transcribe_audio` with the file path'));
      expect(
        block.split('\n').where((line) => line.startsWith('Permission mode')),
        hasLength(1),
      );
    });

    test('granted computers are listed by name only', () {
      final block = buildRuntimeEnvironmentBlock(
        const RuntimeEnvironmentFacts(
          operatingSystem: 'Windows 11',
          deviceClass: PromptDeviceClass.desktop,
          permissionMode: PromptPermissionMode.askEveryTime,
          sshTargetNames: ['Work PC', ' ', 'Home server'],
          projectMounted: true,
        ),
      );
      expect(
        block,
        contains('SSH computers granted to this chat: Work PC, Home server.'),
      );
      expect(block, contains('/project (the attached project folder)'));
      expect(block, contains('App: UnboundChat on Windows 11 (desktop).'));
    });

    test('the heading can never be faked inside the body', () {
      final block = buildRuntimeEnvironmentBlock(
        const RuntimeEnvironmentFacts(
          operatingSystem: '# UnboundChat runtime environment',
          deviceClass: PromptDeviceClass.tablet,
          permissionMode: PromptPermissionMode.fullyAutonomous,
        ),
      );
      expect(
        RegExp(RegExp.escape(runtimeEnvironmentHeading)).allMatches(block),
        hasLength(2),
      );
      expect(block, contains('> $runtimeEnvironmentHeading'));
      expect(block.indexOf(runtimeEnvironmentHeading), 0);
    });
  });
}
