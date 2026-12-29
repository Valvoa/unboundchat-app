// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/home/data/retired_home_preference.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> lines;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    lines = [];
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test('fresh install creates no preference and no cleanup log', () async {
    await cleanupRetiredHomePreference();
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(lines, isEmpty);
  });

  for (final saved in [
    '{"version":1,"mode":"agents","switchCardSeen":true}',
    '{"version":1,"mode":"chat","switchCardSeen":false}',
    'malformed private saved value',
    42,
  ]) {
    test(
      'upgrade removes old choice of type ${saved.runtimeType} once',
      () async {
        SharedPreferences.setMockInitialValues({
          'home_mode_v1': saved,
          'onboarding_completed': true,
          'unrelated_setting': 'retained',
        });
        await cleanupRetiredHomePreference();
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey('home_mode_v1'), isFalse);
        expect(prefs.getBool('onboarding_completed'), isTrue);
        expect(prefs.getString('unrelated_setting'), 'retained');
        expect(
          lines,
          contains(contains('event=ui.home_preference_cleanup.started')),
        );
        expect(
          lines,
          contains(
            allOf(
              contains('event=ui.home_preference_cleanup.ok'),
              contains('count=1'),
            ),
          ),
        );
        final count = lines.length;
        await cleanupRetiredHomePreference();
        expect(lines.length, count);
        expect(
          lines.join('\n'),
          isNot(contains('malformed private saved value')),
        );
      },
    );
  }

  for (final accepted in [false, true]) {
    test(
      'refused or unconfirmed removal logs failure and can retry: $accepted',
      () async {
        SharedPreferences.setMockInitialValues({
          'home_mode_v1': 'private value',
        });
        await expectLater(
          cleanupRetiredHomePreference(
            removePreference: (_, _) async => accepted,
          ),
          throwsStateError,
        );
        expect(
          lines,
          contains(
            allOf(
              contains('event=ui.home_preference_cleanup.failed'),
              contains('errorCode=home_preference_cleanup'),
              contains('errorRuntimeType=StateError'),
            ),
          ),
        );
        expect(
          lines,
          isNot(contains(contains('event=ui.home_preference_cleanup.ok'))),
        );
        expect(
          (await SharedPreferences.getInstance()).containsKey('home_mode_v1'),
          isTrue,
        );
        await cleanupRetiredHomePreference();
        expect(
          (await SharedPreferences.getInstance()).containsKey('home_mode_v1'),
          isFalse,
        );
      },
    );
  }

  for (final timeout in [false, true]) {
    test(
      'read error uses safe typed fields and distinct timeout: $timeout',
      () async {
        final error = timeout
            ? TimeoutException('private value')
            : StateError('private value');
        await expectLater(
          cleanupRetiredHomePreference(
            loadPreferences: () async => throw error,
          ),
          throwsA(same(error)),
        );
        expect(
          lines,
          contains(
            allOf(
              contains(
                'event=ui.home_preference_cleanup.${timeout ? 'timed_out' : 'failed'}',
              ),
              contains('errorCode=home_preference_cleanup'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(lines.join('\n'), isNot(contains('private value')));
      },
    );
  }

  test('pending removal holds completion until actual I/O settles', () async {
    SharedPreferences.setMockInitialValues({'home_mode_v1': 'agents'});
    final entered = Completer<void>();
    final release = Completer<void>();
    var finished = false;
    final cleanup = cleanupRetiredHomePreference(
      removePreference: (prefs, key) async {
        entered.complete();
        await release.future;
        return prefs.remove(key);
      },
    ).then((_) => finished = true);
    await entered.future;
    expect(finished, isFalse);
    expect(
      lines,
      isNot(contains(contains('event=ui.home_preference_cleanup.ok'))),
    );
    release.complete();
    await cleanup;
    expect(finished, isTrue);
  });
}
