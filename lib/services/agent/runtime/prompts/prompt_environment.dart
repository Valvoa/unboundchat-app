// SPDX-License-Identifier: MIT
/// The volatile-tier timestamp line and runtime environment block.
///
/// Both are pure functions of their inputs so the frozen system prompt stays
/// byte-identical for the same session facts.
library;

/// Hermes: agent/prompt_builder.py `RUNTIME_ENVIRONMENT_HEADING`.
///
/// Adapted: "Hermes" became "UnboundChat" in the heading text.
const String runtimeEnvironmentHeading = '# UnboundChat runtime environment';

/// Hermes: agent/prompt_builder.py `RUNTIME_ENVIRONMENT_END`.
///
/// Adapted: "Hermes" became "UnboundChat" in the marker text.
const String runtimeEnvironmentEnd =
    '<!-- End UnboundChat runtime environment -->';

/// Wall-clock facts for the timestamp line.
///
/// [now] and [sessionStart] are read as local wall-clock values (only their
/// calendar fields are used). The zone is passed explicitly instead of being
/// read from `DateTime.timeZoneOffset`, so the rendered bytes do not depend on
/// the machine that builds the prompt.
final class PromptClock {
  const PromptClock({
    required this.now,
    required this.sessionStart,
    required this.utcOffset,
    this.ianaZone,
    this.zoneAbbreviation,
  });

  final DateTime now;
  final DateTime sessionStart;
  final Duration utcOffset;

  /// IANA key such as `Europe/Zagreb`, when the platform exposes one.
  final String? ianaZone;

  /// Abbreviation such as `CEST`, as `DateTime.timeZoneName` reports it.
  final String? zoneAbbreviation;
}

const List<String> _weekdays = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

const List<String> _months = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

/// Python `strftime('%A, %B %d, %Y')` in English, day zero-padded.
String _longDate(DateTime value) =>
    '${_weekdays[value.weekday - 1]}, ${_months[value.month - 1]} '
    '${value.day.toString().padLeft(2, '0')}, ${value.year}';

bool _sameCalendarDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// Hermes: agent/system_prompt.py `_zone_bits` — IANA key, abbreviation when
/// it differs, and the offset as `UTC±HH:MM`.
List<String> _zoneBits(PromptClock clock) {
  final bits = <String>[];
  final iana = clock.ianaZone?.trim() ?? '';
  if (iana.isNotEmpty) bits.add(iana);
  final abbreviation = clock.zoneAbbreviation?.trim() ?? '';
  if (abbreviation.isNotEmpty && abbreviation != iana) bits.add(abbreviation);
  final minutes = clock.utcOffset.inMinutes;
  final sign = minutes < 0 ? '-' : '+';
  final hours = (minutes.abs() ~/ 60).toString().padLeft(2, '0');
  final rest = (minutes.abs() % 60).toString().padLeft(2, '0');
  bits.add('UTC$sign$hours:$rest');
  return bits;
}

/// Hermes: agent/system_prompt.py `_timestamp_line`.
///
/// The first line carries only the session's start date plus the zone, so
/// the prompt stays byte-stable for the whole day. When the prompt is rebuilt
/// (compaction) on a later calendar day, a second "as of" line gives today's
/// date; Hermes pays that cache miss only at a boundary that already
/// invalidated the prefix. Optional trailer lines follow Hermes' order.
///
/// Adapted: the Session ID trailer is never emitted (Hermes omits it unless
/// `pass_session_id` is set, which this runtime has no use for).
String buildTimestampLine(
  PromptClock clock, {
  String? model,
  String? provider,
  String? platform,
}) {
  final zone = _zoneBits(clock);
  final zoneSuffix = zone.isEmpty ? '' : ' (${zone.join(', ')})';
  final buffer = StringBuffer(
    'Conversation started: ${_longDate(clock.sessionStart)}$zoneSuffix',
  );
  if (!_sameCalendarDay(clock.now, clock.sessionStart)) {
    buffer.write(
      "\nToday's date (as of the last context rebuild): "
      '${_longDate(clock.now)} — trust this over the start date for what day '
      'it is now; query tools for exact time.',
    );
  }
  for (final (label, value) in [
    ('Model', model),
    ('Provider', provider),
    ('Platform', platform),
  ]) {
    if (value != null && value.isNotEmpty) buffer.write('\n$label: $value');
  }
  return buffer.toString();
}

/// The permission modes the capability kernel enforces. The prompt only
/// describes the active one; enforcement never depends on the model.
enum PromptPermissionMode {
  askEveryTime(
    'Ask every time — the app asks the user before each action '
    'that needs permission.',
  ),
  semiAutonomous(
    'Semi-autonomous — routine actions run directly and the app '
    'asks the user before sensitive ones.',
  ),
  fullyAutonomous(
    'Fully autonomous — actions run without asking, except the '
    'few the app always confirms.',
  );

  const PromptPermissionMode(this.promptLine);

  /// One-line description shown to the model.
  final String promptLine;
}

/// The device class the app runs on.
enum PromptDeviceClass { phone, tablet, desktop }

/// Facts rendered into the runtime environment block.
final class RuntimeEnvironmentFacts {
  const RuntimeEnvironmentFacts({
    required this.operatingSystem,
    required this.deviceClass,
    required this.permissionMode,
    this.appVersion,
    this.sshTargetNames = const [],
    this.projectMounted = false,
  });

  /// Human-readable OS with version, for example `Android 15`.
  final String operatingSystem;
  final PromptDeviceClass deviceClass;
  final PromptPermissionMode permissionMode;
  final String? appVersion;

  /// Display names of the SSH targets granted to this chat, in grant order.
  /// Names only: hosts, users and keys never enter the prompt.
  final List<String> sshTargetNames;

  /// Whether a project folder is attached (the /project mount exists).
  final bool projectMounted;
}

/// Hermes: agent/system_prompt.py (runtime block assembly in
/// `build_system_prompt_parts`) and agent/prompt_builder.py
/// `build_environment_hints` / `_remote_backend_hint`.
///
/// Adapted: Hermes describes the terminal backend its terminal *and file*
/// tools run in. Here the file tools always work on the app workspace and
/// `terminal` exists only for granted SSH computers, so the block states the
/// app, OS and device class, that there is no local shell, the mounts, the
/// granted computers (names only) and the active permission mode. The
/// heading is escaped with "> " inside the body exactly as Hermes does, so
/// quoted text can never fake the renderer-owned delimiter.
String buildRuntimeEnvironmentBlock(RuntimeEnvironmentFacts facts) {
  final version = facts.appVersion?.trim() ?? '';
  final app = version.isEmpty ? 'UnboundChat' : 'UnboundChat $version';
  final mounts = [
    "/chat (this chat's files, kept across messages)",
    if (facts.projectMounted) '/project (the attached project folder)',
    '/home (files shared by all chats)',
  ];
  final targets = facts.sshTargetNames
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty)
      .toList(growable: false);
  final lines = <String>[
    'App: $app on ${facts.operatingSystem} (${facts.deviceClass.name}).',
    'There is no local terminal or shell on this device. The file tools '
        '(read_file, write_file, patch, search_files) work on the app '
        'workspace: ${mounts.join(', ')}.',
    'For speech in audio attachments or workspace audio files, use '
        '`transcribe_audio` with the file path. Reading binary bytes with '
        '`read_file` does not transcribe speech. If the tool reports no helper, '
        'ask the user to configure a transcription helper.',
    if (targets.isEmpty)
      'No SSH computer is granted to this chat, so there is no terminal '
          'tool; if a task needs one, tell the user they can connect a '
          'computer over SSH.'
    else
      'SSH computers granted to this chat: ${targets.join(', ')}. The '
          '`terminal` and `process` tools run commands on them — NOT on this '
          'device — and the file tools cannot reach their files, so use '
          'terminal for those.',
    'Permission mode: ${facts.permissionMode.promptLine} The app enforces '
        'this, so call tools normally rather than asking for permission in '
        'chat.',
  ];
  final body = lines
      .join('\n')
      .replaceAll(runtimeEnvironmentHeading, '> $runtimeEnvironmentHeading');
  return '$runtimeEnvironmentHeading\n\n$body\n\n$runtimeEnvironmentEnd';
}
