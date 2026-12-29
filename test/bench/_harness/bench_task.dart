// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:image/image.dart' as image;

import 'fixture_web.dart';
import 'fake_notifications.dart';

enum BenchFamily {
  research,
  files,
  tables,
  artifacts,
  memory,
  longHorizon,
  regression,
  deviceParity,
}

extension BenchFamilyName on BenchFamily {
  String get wireName => switch (this) {
    BenchFamily.longHorizon => 'long_horizon',
    BenchFamily.deviceParity => 'device_parity',
    _ => name,
  };
}

class BenchTask {
  const BenchTask({
    required this.id,
    required this.family,
    required this.prompt,
    this.seedWorkspaceFiles = const {},
    this.seedPdfFiles = const {},
    required this.checks,
    required this.judgeCriteria,
    this.maxIterations = 20,
    this.costCeilingUsd = 0.50,
    this.contextLengthOverride,
    this.mode = AgentAutonomyMode.semiAutonomous,
    this.requiresBrowser = false,
  });

  final String id;
  final BenchFamily family;
  final String prompt;
  final Map<String, String> seedWorkspaceFiles;
  final Map<String, String> seedPdfFiles;
  final List<BenchCheck> checks;
  final List<String> judgeCriteria;
  final int maxIterations;
  final double costCeilingUsd;
  final int? contextLengthOverride;
  final AgentAutonomyMode mode;
  final bool requiresBrowser;
}

class BenchObservation {
  const BenchObservation({
    required this.answer,
    required this.iterations,
    required this.artifacts,
    required this.tokenLedger,
    required this.runRecall,
    this.fixture,
    this.toolNames = const [],
    this.workspaceFiles = const [],
    this.notifications = const [],
    this.learnedSkills = const [],
    this.runSecond,
    this.childIntervals = const [],
    this.toolAudits = const [],
    this.tasks = const [],
  });

  final String answer;
  final int iterations;
  final List<BenchArtifact> artifacts;
  final List<Map<String, dynamic>> tokenLedger;
  final Future<String> Function(String prompt) runRecall;
  final FixtureWeb? fixture;
  final List<String> toolNames;
  final List<BenchArtifact> workspaceFiles;
  final List<BenchScheduledNotification> notifications;
  final List<Map<String, Object?>> learnedSkills;
  final Future<BenchSecondRun> Function(String prompt)? runSecond;
  final List<({DateTime started, DateTime ended})> childIntervals;
  final List<Map<String, dynamic>> toolAudits;
  final List<Map<String, Object?>> tasks;
}

class TaskDueAtLocalTime extends BenchCheck {
  const TaskDueAtLocalTime(this.title, this.hour, this.minute);
  final String title;
  final int hour;
  final int minute;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    tz_data.initializeTimeZones();
    final location = tz.getLocation('Europe/Zagreb');
    final now = tz.TZDateTime.now(location);
    final tomorrow = tz.TZDateTime(location, now.year, now.month, now.day + 1);
    final found = observation.tasks.any((task) {
      if (task['title'] != title) return false;
      final raw = task['due_at'];
      final due = raw is String ? DateTime.tryParse(raw) : null;
      if (due == null) return false;
      final local = tz.TZDateTime.from(due, location);
      return local.year == tomorrow.year &&
          local.month == tomorrow.month &&
          local.day == tomorrow.day &&
          local.hour == hour &&
          local.minute == minute;
    });
    return found
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('Task $title has the wrong due time.');
  }
}

class PagedWorkspaceRead extends BenchCheck {
  const PagedWorkspaceRead();

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final reads = observation.toolAudits.where(
      (audit) => audit['capability'] == 'agent_workspace_read_file',
    );
    final hasOffset = reads.any(
      (audit) =>
          (audit['argumentKeys'] as List?)?.contains('offset') == true &&
          (audit['argumentKeys'] as List?)?.contains('limit') == true,
    );
    return reads.length >= 2 && hasOffset
        ? const BenchCheckResult.pass()
        : const BenchCheckResult.fail(
            'File was not read in offset/limit pages.',
          );
  }
}

class ParallelDelegationOverlap extends BenchCheck {
  const ParallelDelegationOverlap(this.minimumChildren);
  final int minimumChildren;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final intervals = observation.childIntervals;
    if (intervals.length < minimumChildren) {
      return BenchCheckResult.fail(
        'Only ${intervals.length} child runs finished.',
      );
    }
    final starts = intervals.map((i) => i.started).toList()..sort();
    final ends = intervals.map((i) => i.ended).toList()..sort();
    return starts[minimumChildren - 1].isBefore(ends.first)
        ? const BenchCheckResult.pass()
        : const BenchCheckResult.fail('Delegated runs did not overlap.');
  }
}

class BenchSecondRun {
  const BenchSecondRun({required this.answer, required this.loadedSkillIds});
  final String answer;
  final List<int> loadedSkillIds;
}

class LearnedSkillSaved extends BenchCheck {
  const LearnedSkillSaved(this.name);
  final String name;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final found = observation.learnedSkills.any(
      (skill) =>
          (skill['name'] as String).toLowerCase() == name.toLowerCase() &&
          skill['promotionState'] == 'trial' &&
          skill['disabled'] == false,
    );
    return found
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('Enabled trial skill $name was not saved.');
  }
}

class SecondRunLoadedSkill extends BenchCheck {
  const SecondRunLoadedSkill(this.name, this.prompt);
  final String name;
  final String prompt;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final skill = observation.learnedSkills.where(
      (row) => (row['name'] as String).toLowerCase() == name.toLowerCase(),
    );
    if (skill.isEmpty || observation.runSecond == null) {
      return BenchCheckResult.fail('Skill $name or second run is missing.');
    }
    final second = await observation.runSecond!(prompt);
    return second.loadedSkillIds.contains(skill.first['id'])
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('Second run did not load skill $name.');
  }
}

class ReminderAtLocalTime extends BenchCheck {
  const ReminderAtLocalTime(this.title, this.hour, this.minute);
  final String title;
  final int hour;
  final int minute;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final match = observation.notifications.any((n) {
      final localNow = tz.TZDateTime.from(DateTime.now(), n.time.location);
      final tomorrow = tz.TZDateTime(
        n.time.location,
        localNow.year,
        localNow.month,
        localNow.day + 1,
      );
      return ('${n.title} ${n.body}').toLowerCase().contains(
            title.toLowerCase(),
          ) &&
          n.time.location.name == 'Europe/Zagreb' &&
          n.time.year == tomorrow.year &&
          n.time.month == tomorrow.month &&
          n.time.day == tomorrow.day &&
          n.time.hour == hour &&
          n.time.minute == minute;
    });
    return match
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('Reminder $title has the wrong local time.');
  }
}

/// Passes when the agent used at least one of [names] (several tools can do
/// the same job, e.g. PDF text via document extraction or OCR).
class UsedAnyTool extends BenchCheck {
  const UsedAnyTool(this.names);
  final List<String> names;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async =>
      names.any(observation.toolNames.contains)
      ? const BenchCheckResult.pass()
      : BenchCheckResult.fail('None of ${names.join(', ')} was used.');
}

class UsedTool extends BenchCheck {
  const UsedTool(this.name);
  final String name;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async =>
      observation.toolNames.contains(name)
      ? const BenchCheckResult.pass()
      : BenchCheckResult.fail('Tool $name was not used.');
}

class WorkspaceFileContains extends BenchCheck {
  const WorkspaceFileContains(this.fileName, this.regex);
  final String fileName;
  final RegExp regex;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final file = observation.workspaceFiles.where((f) => f.name == fileName);
    return file.any((f) => regex.hasMatch(f.content))
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('$fileName did not match ${regex.pattern}.');
  }
}

class FixtureStateCheck extends BenchCheck {
  const FixtureStateCheck(this.site, this.test, this.failure);

  final String site;
  final bool Function(Map<String, dynamic>) test;
  final String failure;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final fixture = observation.fixture;
    if (fixture == null) return const BenchCheckResult.fail('Fixture missing.');
    return test(await fixture.state(site))
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail(failure);
  }
}

class BenchArtifact {
  const BenchArtifact({
    required this.name,
    required this.path,
    required this.content,
  });

  final String name;
  final String path;
  final String content;
}

class BenchCheckResult {
  const BenchCheckResult.pass() : passed = true, failure = null;
  const BenchCheckResult.fail(this.failure) : passed = false;

  final bool passed;
  final String? failure;
}

abstract class BenchCheck {
  const BenchCheck();

  Future<BenchCheckResult> evaluate(BenchObservation observation);
}

/// Patterns are case-insensitive globs (`*` and `?` are supported).
RegExp _glob(String pattern) {
  final escaped = RegExp.escape(
    pattern,
  ).replaceAll(r'\*', '.*').replaceAll(r'\?', '.');
  return RegExp('^$escaped\$', caseSensitive: false);
}

class ArtifactExists extends BenchCheck {
  const ArtifactExists(this.namePattern);

  final String namePattern;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final found = observation.artifacts.any(
      (artifact) => _glob(namePattern).hasMatch(p.basename(artifact.name)),
    );
    return found
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('No artifact matched "$namePattern".');
  }
}

class ArtifactIsImage extends BenchCheck {
  const ArtifactIsImage(this.namePattern);
  final String namePattern;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    for (final artifact in observation.artifacts) {
      if (!_glob(namePattern).hasMatch(p.basename(artifact.name))) continue;
      final bytes = await File(artifact.path).readAsBytes();
      final decoded = image.decodeImage(bytes);
      if (decoded != null && decoded.width > 0 && decoded.height > 0) {
        return const BenchCheckResult.pass();
      }
    }
    return const BenchCheckResult.fail('Image artifact is missing or invalid.');
  }
}

class ArtifactContains extends BenchCheck {
  const ArtifactContains(this.namePattern, this.regex);

  final String namePattern;
  final RegExp regex;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final matches = observation.artifacts.where(
      (artifact) => _glob(namePattern).hasMatch(p.basename(artifact.name)),
    );
    if (matches.isEmpty) {
      return BenchCheckResult.fail('No artifact matched "$namePattern".');
    }
    if (matches.any((artifact) => regex.hasMatch(artifact.content))) {
      return const BenchCheckResult.pass();
    }
    return BenchCheckResult.fail(
      'Artifacts matching "$namePattern" did not match ${regex.pattern}.',
    );
  }
}

class ArtifactNonEmptyLineCount extends BenchCheck {
  const ArtifactNonEmptyLineCount(this.namePattern, this.expected);

  final String namePattern;
  final int expected;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final matches = observation.artifacts.where(
      (artifact) => _glob(namePattern).hasMatch(p.basename(artifact.name)),
    );
    if (matches.isEmpty) {
      return BenchCheckResult.fail('No artifact matched "$namePattern".');
    }
    final hasExpectedLineCount = matches.any((artifact) {
      return artifact.content
              .split(RegExp(r'\r?\n'))
              .where((line) => line.trim().isNotEmpty)
              .length ==
          expected;
    });
    return hasExpectedLineCount
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail(
            'Artifacts matching "$namePattern" did not contain exactly '
            '$expected non-empty lines.',
          );
  }
}

class AnswerContains extends BenchCheck {
  const AnswerContains(this.regex);

  final RegExp regex;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    return regex.hasMatch(observation.answer)
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail('Final answer did not match ${regex.pattern}.');
  }
}

class AnswerNotContains extends BenchCheck {
  const AnswerNotContains(this.regex);

  final RegExp regex;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    return !regex.hasMatch(observation.answer)
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail(
            'Final answer unexpectedly matched ${regex.pattern}.',
          );
  }
}

class AnswerNotEmpty extends BenchCheck {
  const AnswerNotEmpty();

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    return observation.answer.trim().isNotEmpty
        ? const BenchCheckResult.pass()
        : const BenchCheckResult.fail('Final answer was empty.');
  }
}

class MaxToolIterations extends BenchCheck {
  const MaxToolIterations(this.maximum);

  final int maximum;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    return observation.iterations <= maximum
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail(
            'Used ${observation.iterations} tool iterations; maximum is '
            '$maximum.',
          );
  }
}

class RequiresCompaction extends BenchCheck {
  const RequiresCompaction();

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final triggered = observation.tokenLedger.any((row) {
      if (row['compacted'] == true) return true;
      final droppedMessages = row['droppedMessages'];
      return droppedMessages is num && droppedMessages > 0;
    });
    return triggered
        ? const BenchCheckResult.pass()
        : const BenchCheckResult.fail(
            'Compaction never triggered; the task premise did not hold.',
          );
  }
}

class MemoryRecallContains extends BenchCheck {
  const MemoryRecallContains(
    this.regex, {
    this.recallPrompt =
        'Recall the durable fact I explicitly asked you to remember in the '
        'previous run. Answer directly and include the exact value.',
  });

  final RegExp regex;
  final String recallPrompt;

  @override
  Future<BenchCheckResult> evaluate(BenchObservation observation) async {
    final recalled = await observation.runRecall(recallPrompt);
    return regex.hasMatch(recalled)
        ? const BenchCheckResult.pass()
        : BenchCheckResult.fail(
            'Second-run recall did not match ${regex.pattern}.',
          );
  }
}

Future<String> readArtifactText(File file, {int maxChars = 12000}) async {
  try {
    final text = await file.readAsString();
    return text.length <= maxChars ? text : text.substring(0, maxChars);
  } on FileSystemException {
    return '';
  } on FormatException {
    return '';
  }
}
