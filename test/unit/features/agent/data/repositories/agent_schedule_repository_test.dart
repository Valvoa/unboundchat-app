// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('daily wall time crosses spring and autumn DST', () {
    const rule = AgentScheduleRule.daily(time: '07:30');
    expect(
      nextAgentScheduleDue(rule, 'Europe/Zagreb', DateTime.utc(2026, 3, 28, 7)),
      DateTime.utc(2026, 3, 29, 5, 30),
    );
    expect(
      nextAgentScheduleDue(
        rule,
        'Europe/Zagreb',
        DateTime.utc(2026, 10, 24, 7),
      ),
      DateTime.utc(2026, 10, 25, 6, 30),
    );
  });

  test('missing wall time moves forward on spring DST day', () {
    const rule = AgentScheduleRule.daily(time: '02:30');
    expect(
      nextAgentScheduleDue(rule, 'Europe/Zagreb', DateTime.utc(2026, 3, 28, 8)),
      DateTime.utc(2026, 3, 29, 1, 30),
    );
  });

  test('weekdays and interval use their own clocks', () {
    const weekdays = AgentScheduleRule.weekly(
      time: '07:30',
      weekdays: [1, 2, 3, 4, 5],
    );
    expect(
      nextAgentScheduleDue(
        weekdays,
        'Europe/Zagreb',
        DateTime.utc(2026, 9, 25, 9),
      ),
      DateTime.utc(2026, 9, 28, 5, 30),
    );
    const interval = AgentScheduleRule.interval(everyHours: 6);
    expect(
      nextAgentScheduleDue(
        interval,
        'Europe/Zagreb',
        DateTime.utc(2026, 9, 25, 9),
        anchor: DateTime.utc(2026, 9, 25, 1),
      ),
      DateTime.utc(2026, 9, 25, 13),
    );
  });

  test('past one-off has no next due time', () {
    final rule = AgentScheduleRule.once(at: DateTime.utc(2026, 9, 25));
    expect(
      nextAgentScheduleDue(rule, 'Europe/Zagreb', DateTime.utc(2026, 9, 26)),
      isNull,
    );
  });

  test('account storage is bounded and isolated', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final alice = AgentScheduleRepository(
      preferences: prefs,
      identity: LocalDataIdentity.authenticated('alice'),
    );
    final bob = AgentScheduleRepository(
      preferences: prefs,
      identity: LocalDataIdentity.authenticated('bob'),
    );
    final created = await alice.create(
      conversationId: 3,
      conversationSyncId: 'conversation-3',
      title: 'Brief',
      prompt: 'Summarize my day',
      rule: const AgentScheduleRule.daily(time: '07:30'),
      timezone: 'Europe/Zagreb',
      now: DateTime.utc(2026, 9, 25),
    );
    expect(created.id, isNotEmpty);
    expect((await alice.list()).single.prompt, 'Summarize my day');
    expect(await bob.list(), isEmpty);
    await alice.delete(created.id);
    expect(await alice.list(), isEmpty);
  });
}
