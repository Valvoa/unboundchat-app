// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import 'package:uuid/uuid.dart';

import '../../../../core/local_data/local_data_identity.dart';

/// Admission result for a saved task before its model work completes.
final class AgentScheduledStart {
  const AgentScheduledStart.started(this.runSyncId)
    : blockedReason = null,
      isUnknown = false;
  const AgentScheduledStart.blocked(this.blockedReason)
    : runSyncId = null,
      isUnknown = false;
  const AgentScheduledStart.unknown()
    : runSyncId = null,
      blockedReason = null,
      isUnknown = true;

  final String? runSyncId;
  final String? blockedReason;
  final bool isUnknown;
}

/// A local recurrence rule. Weekdays use ISO numbers: Monday is one.
final class AgentScheduleRule {
  const AgentScheduleRule.once({required this.at})
    : kind = 'once',
      time = null,
      weekdays = const [],
      everyHours = null;

  const AgentScheduleRule.daily({required this.time})
    : kind = 'daily',
      at = null,
      weekdays = const [],
      everyHours = null;

  const AgentScheduleRule.weekly({required this.time, required this.weekdays})
    : kind = 'weekly',
      at = null,
      everyHours = null;

  const AgentScheduleRule.interval({required this.everyHours})
    : kind = 'interval',
      at = null,
      time = null,
      weekdays = const [];

  final String kind;
  final DateTime? at;
  final String? time;
  final List<int> weekdays;
  final int? everyHours;

  void validate() {
    switch (kind) {
      case 'once':
        if (at == null) throw const FormatException('Missing one-off time');
      case 'daily':
        _minuteOfDay(time);
      case 'weekly':
        _minuteOfDay(time);
        if (weekdays.isEmpty ||
            weekdays.length > 7 ||
            weekdays.toSet().length != weekdays.length ||
            weekdays.any((day) => day < 1 || day > 7)) {
          throw const FormatException('Invalid weekdays');
        }
      case 'interval':
        if (everyHours == null || everyHours! < 1 || everyHours! > 24) {
          throw const FormatException('Invalid interval');
        }
      default:
        throw const FormatException('Invalid schedule kind');
    }
  }

  Map<String, Object?> toJson() => {
    'kind': kind,
    if (at != null) 'at': at!.toUtc().toIso8601String(),
    if (time != null) 'time': time,
    if (weekdays.isNotEmpty) 'weekdays': weekdays,
    if (everyHours != null) 'everyHours': everyHours,
  };

  factory AgentScheduleRule.fromJson(Map<String, dynamic> json) {
    final rule = switch (json['kind']) {
      'once' => AgentScheduleRule.once(
        at: DateTime.parse(json['at'] as String),
      ),
      'daily' => AgentScheduleRule.daily(time: json['time'] as String),
      'weekly' => AgentScheduleRule.weekly(
        time: json['time'] as String,
        weekdays: (json['weekdays'] as List).cast<int>(),
      ),
      'interval' => AgentScheduleRule.interval(
        everyHours: json['everyHours'] as int,
      ),
      _ => throw const FormatException('Invalid schedule kind'),
    };
    rule.validate();
    return rule;
  }
}

int _minuteOfDay(String? value) {
  if (value == null || !RegExp(r'^\d\d:\d\d$').hasMatch(value)) {
    throw const FormatException('Use HH:MM');
  }
  final hour = int.parse(value.substring(0, 2));
  final minute = int.parse(value.substring(3, 5));
  if (hour > 23 || minute > 59) throw const FormatException('Invalid time');
  return hour * 60 + minute;
}

/// Finds the next occurrence strictly after [after], using local wall time.
/// A missing spring-clock time moves forward by the size of the DST gap.
DateTime? nextAgentScheduleDue(
  AgentScheduleRule rule,
  String timezone,
  DateTime after, {
  DateTime? anchor,
}) {
  rule.validate();
  tz_data.initializeTimeZones();
  final location = tz.getLocation(timezone);
  final utcAfter = after.toUtc();
  if (rule.kind == 'once') {
    final at = rule.at!.toUtc();
    return at.isAfter(utcAfter) ? at : null;
  }
  if (rule.kind == 'interval') {
    final start = (anchor ?? after).toUtc();
    final period = Duration(hours: rule.everyHours!);
    if (start.isAfter(utcAfter)) return start;
    final elapsed = utcAfter.difference(start).inMicroseconds;
    final cycles = elapsed ~/ period.inMicroseconds + 1;
    return start.add(Duration(microseconds: cycles * period.inMicroseconds));
  }
  final minute = _minuteOfDay(rule.time);
  final localAfter = tz.TZDateTime.from(utcAfter, location);
  // Seven days suffice for every weekly rule; eight covers the strict boundary.
  for (var offset = 0; offset <= 8; offset++) {
    final date = tz.TZDateTime(
      location,
      localAfter.year,
      localAfter.month,
      localAfter.day + offset,
    );
    if (rule.kind == 'weekly' && !rule.weekdays.contains(date.weekday)) {
      continue;
    }
    final candidate = tz.TZDateTime(
      location,
      date.year,
      date.month,
      date.day,
      minute ~/ 60,
      minute % 60,
    );
    if (candidate.isAfter(utcAfter)) return candidate.toUtc();
  }
  throw StateError('No next occurrence for valid schedule');
}

/// One account's saved task and its latest execution result.
final class AgentSchedule {
  const AgentSchedule({
    required this.id,
    required this.conversationId,
    required this.conversationSyncId,
    required this.title,
    required this.prompt,
    required this.recipeId,
    required this.rule,
    required this.timezone,
    required this.enabled,
    required this.createdAt,
    required this.lastRunAt,
    required this.lastRunSyncId,
    required this.lastOutcome,
    required this.nextDueAt,
  });

  final String id;
  final int conversationId;
  final String? conversationSyncId;
  final String title;
  final String prompt;
  final int? recipeId;
  final AgentScheduleRule rule;
  final String timezone;
  final bool enabled;
  final DateTime createdAt;
  final DateTime? lastRunAt;
  final String? lastRunSyncId;
  final String? lastOutcome;
  final DateTime? nextDueAt;

  AgentSchedule copyWith({
    String? title,
    String? prompt,
    AgentScheduleRule? rule,
    bool? enabled,
    DateTime? lastRunAt,
    String? lastRunSyncId,
    bool clearLastRunSyncId = false,
    String? lastOutcome,
    DateTime? nextDueAt,
    bool clearNextDue = false,
  }) => AgentSchedule(
    id: id,
    conversationId: conversationId,
    conversationSyncId: conversationSyncId,
    title: title ?? this.title,
    prompt: prompt ?? this.prompt,
    recipeId: recipeId,
    rule: rule ?? this.rule,
    timezone: timezone,
    enabled: enabled ?? this.enabled,
    createdAt: createdAt,
    lastRunAt: lastRunAt ?? this.lastRunAt,
    lastRunSyncId: clearLastRunSyncId
        ? null
        : lastRunSyncId ?? this.lastRunSyncId,
    lastOutcome: lastOutcome ?? this.lastOutcome,
    nextDueAt: clearNextDue ? null : nextDueAt ?? this.nextDueAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'conversationId': conversationId,
    'conversationSyncId': conversationSyncId,
    'title': title,
    'prompt': prompt,
    'recipeId': recipeId,
    'rule': rule.toJson(),
    'timezone': timezone,
    'enabled': enabled,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'lastRunAt': lastRunAt?.toUtc().toIso8601String(),
    'lastRunSyncId': lastRunSyncId,
    'lastOutcome': lastOutcome,
    'nextDueAt': nextDueAt?.toUtc().toIso8601String(),
  };

  factory AgentSchedule.fromJson(Map<String, dynamic> json) => AgentSchedule(
    id: json['id'] as String,
    conversationId: json['conversationId'] as int,
    conversationSyncId: json['conversationSyncId'] as String?,
    title: json['title'] as String,
    prompt: json['prompt'] as String,
    recipeId: json['recipeId'] as int?,
    rule: AgentScheduleRule.fromJson(
      (json['rule'] as Map).cast<String, dynamic>(),
    ),
    timezone: json['timezone'] as String,
    enabled: json['enabled'] as bool,
    createdAt: DateTime.parse(json['createdAt'] as String),
    lastRunAt: DateTime.tryParse(json['lastRunAt'] as String? ?? ''),
    lastRunSyncId: json['lastRunSyncId'] as String?,
    lastOutcome: json['lastOutcome'] as String?,
    nextDueAt: DateTime.tryParse(json['nextDueAt'] as String? ?? ''),
  );
}

/// Stores at most 50 schedules in account-scoped SharedPreferences JSON.
final class AgentScheduleRepository {
  AgentScheduleRepository({
    required SharedPreferences preferences,
    required LocalDataIdentity identity,
  }) : _preferences = preferences,
       _key = localDataPreferenceKey(identity, 'agent_schedules_v1');

  static const maxSchedules = 50;
  final SharedPreferences _preferences;
  final String _key;
  final _changes = StreamController<void>.broadcast();
  Future<void> _pending = Future<void>.value();

  /// Emits after each saved change in this account.
  Stream<void> get changes => _changes.stream;

  Future<List<AgentSchedule>> list() async {
    await _pending;
    final raw = _preferences.getString(_key);
    if (raw == null) return const [];
    final values = jsonDecode(raw) as List;
    if (values.length > maxSchedules) {
      throw const FormatException('Too many saved schedules');
    }
    return values
        .map(
          (value) =>
              AgentSchedule.fromJson((value as Map).cast<String, dynamic>()),
        )
        .toList(growable: false);
  }

  Future<AgentSchedule> create({
    required int conversationId,
    required String? conversationSyncId,
    required String title,
    required String prompt,
    required AgentScheduleRule rule,
    required String timezone,
    int? recipeId,
    DateTime? now,
  }) async {
    _validateFields(conversationId, title, prompt, rule, timezone);
    if (recipeId != null && recipeId < 1) {
      throw const FormatException('Invalid recipe id');
    }
    final created = (now ?? DateTime.now()).toUtc();
    final next = nextAgentScheduleDue(rule, timezone, created, anchor: created);
    if (next == null) {
      throw const FormatException('One-off time must be in the future');
    }
    final schedule = AgentSchedule(
      id: const Uuid().v4(),
      conversationId: conversationId,
      conversationSyncId: conversationSyncId,
      title: title.trim(),
      prompt: prompt.trim(),
      recipeId: recipeId,
      rule: rule,
      timezone: timezone,
      enabled: true,
      createdAt: created,
      lastRunAt: null,
      lastRunSyncId: null,
      lastOutcome: null,
      nextDueAt: next,
    );
    await _mutate((items) {
      if (items.length >= maxSchedules) {
        throw StateError('Schedule limit reached');
      }
      return [...items, schedule];
    });
    return schedule;
  }

  Future<AgentSchedule> update(
    String id, {
    String? title,
    String? prompt,
    AgentScheduleRule? rule,
    bool? enabled,
    DateTime? now,
  }) async {
    AgentSchedule? updated;
    await _mutate((items) {
      final index = items.indexWhere((item) => item.id == id);
      if (index < 0) throw StateError('Schedule not found');
      final old = items[index];
      final newRule = rule ?? old.rule;
      _validateFields(
        old.conversationId,
        title ?? old.title,
        prompt ?? old.prompt,
        newRule,
        old.timezone,
      );
      final next = rule == null
          ? old.nextDueAt
          : nextAgentScheduleDue(
              newRule,
              old.timezone,
              (now ?? DateTime.now()).toUtc(),
              anchor: old.createdAt,
            );
      updated = old.copyWith(
        title: title?.trim(),
        prompt: prompt?.trim(),
        rule: newRule,
        enabled: enabled,
        nextDueAt: next,
        clearNextDue: next == null,
      );
      return [...items]..[index] = updated!;
    });
    return updated!;
  }

  /// Saves one run result and advances beyond the current time once.
  Future<AgentSchedule> recordRun(
    String id, {
    required String outcome,
    String? runSyncId,
    DateTime? now,
  }) async {
    AgentSchedule? updated;
    await _mutate((items) {
      final index = items.indexWhere((item) => item.id == id);
      if (index < 0) throw StateError('Schedule not found');
      final old = items[index];
      final at = (now ?? DateTime.now()).toUtc();
      final next = nextAgentScheduleDue(
        old.rule,
        old.timezone,
        at,
        anchor: old.createdAt,
      );
      updated = old.copyWith(
        lastRunAt: at,
        lastRunSyncId: runSyncId,
        clearLastRunSyncId: runSyncId == null,
        lastOutcome: outcome,
        enabled: next == null ? false : old.enabled,
        nextDueAt: next,
        clearNextDue: next == null,
      );
      return [...items]..[index] = updated!;
    });
    return updated!;
  }

  Future<void> delete(String id) async {
    await _mutate((items) => items.where((item) => item.id != id).toList());
  }

  Future<void> _mutate(
    List<AgentSchedule> Function(List<AgentSchedule>) change,
  ) async {
    final done = Completer<void>();
    final previous = _pending;
    _pending = done.future;
    try {
      await previous;
      final raw = _preferences.getString(_key);
      final items = raw == null
          ? <AgentSchedule>[]
          : (jsonDecode(raw) as List)
                .map(
                  (value) => AgentSchedule.fromJson(
                    (value as Map).cast<String, dynamic>(),
                  ),
                )
                .toList();
      final changed = change(items);
      if (!await _preferences.setString(
        _key,
        jsonEncode(changed.map((item) => item.toJson()).toList()),
      )) {
        throw StateError('Could not save schedules');
      }
      _changes.add(null);
    } finally {
      done.complete();
    }
  }

  static void _validateFields(
    int conversationId,
    String title,
    String prompt,
    AgentScheduleRule rule,
    String timezone,
  ) {
    if (conversationId < 1 ||
        title.trim().isEmpty ||
        title.length > 120 ||
        prompt.trim().isEmpty ||
        prompt.length > 4000) {
      throw const FormatException('Invalid schedule content');
    }
    rule.validate();
    tz_data.initializeTimeZones();
    tz.getLocation(timezone);
  }
}

/// Resolves the current account's schedule store without crossing partitions.
final agentScheduleRepositoryProvider = FutureProvider<AgentScheduleRepository>(
  (ref) async {
    final identity = ref.watch(localDataIdentityProvider);
    final preferences = await ref.watch(
      localDataSharedPreferencesProvider(identity),
    );
    return AgentScheduleRepository(
      preferences: preferences,
      identity: identity,
    );
  },
);
