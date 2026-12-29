// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../tool/verify_l10n.dart';

void main() {
  _modeTests();

  group('identicalToSourceKeys', () {
    test('flags values that are still byte-identical to English', () {
      final source = <String, dynamic>{
        'greetingEvening': 'Good evening',
        'greetingMorning': 'Good morning',
      };
      final target = <String, dynamic>{
        'greetingEvening': 'Good evening',
        'greetingMorning': 'Guten Morgen',
      };

      expect(L10nVerifier.identicalToSourceKeys(source, target), {
        'greetingEvening',
      });
    });

    test('ignores metadata, empty values and TODO placeholders', () {
      final source = <String, dynamic>{
        'sameMeta': 'Shared',
        'blank': '',
        'todoKey': 'Untranslated',
        'plain': 'Plain',
      };
      final target = <String, dynamic>{
        '@sameMeta': {'description': 'Shared'},
        'sameMeta': 'Geteilt',
        'blank': '   ',
        'todoKey': '$todoPrefix Untranslated',
        'plain': 'Plain',
      };

      expect(L10nVerifier.identicalToSourceKeys(source, target), {'plain'});
    });

    test('reports nothing when every value is translated', () {
      final source = <String, dynamic>{'a': 'One', 'b': 'Two'};
      final target = <String, dynamic>{'a': 'Eins', 'b': 'Zwei'};

      expect(L10nVerifier.identicalToSourceKeys(source, target), isEmpty);
    });

    test('is reporting-only: the verifier defaults leave it off', () {
      expect(L10nVerifier().identicalToEnglishReport, isFalse);
      expect(
        L10nVerifier(identicalToEnglishReport: true).identicalToEnglishReport,
        isTrue,
      );
    });
  });

  test('allowlist leaves only unapproved matches and spots stale entries', () {
    final source = <String, dynamic>{
      'brand': 'UnboundChat',
      'ok': 'OK',
      'greeting': 'Hello',
      'changed': 'Changed',
    };
    final target = <String, dynamic>{
      'brand': 'UnboundChat',
      'ok': 'OK',
      'greeting': 'Hello',
      'changed': 'Geändert',
    };
    final result = L10nVerifier.checkIdenticalAllowlist(
      source,
      target,
      globalKeys: {'brand', 'removed'},
      localeKeys: {'ok', 'changed'},
    );

    expect(result.unapproved, {'greeting'});
    expect(result.stale, {'changed', 'removed'});
  });

  test('global exception expires when no locale still matches', () {
    expect(
      L10nVerifier.staleGlobalAllowlistKeys(
        {'brand': 'UnboundChat', 'removed': 'Old'},
        {
          'de': {'brand': 'Ungebundener Chat'},
          'fr': {'brand': 'Chat libre'},
        },
        {'brand', 'removed'},
      ),
      {'brand', 'removed'},
    );
  });

  test('agent output and workflow labels use the intended meanings', () {
    final ko =
        jsonDecode(File('lib/l10n/app_ko.arb').readAsStringSync())
            as Map<String, dynamic>;
    final zh =
        jsonDecode(File('lib/l10n/app_zh.arb').readAsStringSync())
            as Map<String, dynamic>;
    final ru =
        jsonDecode(File('lib/l10n/app_ru.arb').readAsStringSync())
            as Map<String, dynamic>;

    expect(ko['agentRunFileKindArtifact'], '생성된 파일');
    expect(zh['agentRecipesCreate'], '创建工作流程模板');
    expect(
      ru['agentRecipeBuiltinDraftArtifactDescription'],
      'Создайте черновик файла в рабочей области, например Markdown, текст, JSON или CSV.',
    );
  });

  test('agent capability labels name actions instead of giving commands', () {
    for (final (locale, key, expected) in [
      (
        'hi',
        'agentCapabilityWorkspaceCreateEmailDraft',
        'ईमेल ड्राफ्ट निर्माण',
      ),
      (
        'uk',
        'agentCapabilityWorkspaceReadFile',
        'Читання файлу робочої області',
      ),
      ('el', 'agentCapabilityWorkspaceWriteNote', 'Εγγραφή σημείωσης'),
      (
        'ru',
        'agentCapabilityBrowserDraftSubmit',
        'Подготовка подтверждения отправки в браузере',
      ),
    ]) {
      final arb =
          jsonDecode(File('lib/l10n/app_$locale.arb').readAsStringSync())
              as Map<String, dynamic>;
      expect(arb[key], expected);
    }
  });

  test('run status and spending follow-ups are already translated', () {
    final en =
        jsonDecode(File('lib/l10n/app_en.arb').readAsStringSync())
            as Map<String, dynamic>;
    final zh =
        jsonDecode(File('lib/l10n/app_zh.arb').readAsStringSync())
            as Map<String, dynamic>;
    final de =
        jsonDecode(File('lib/l10n/app_de.arb').readAsStringSync())
            as Map<String, dynamic>;
    expect(zh['agentRunStepStatusRunning'], '进行中');
    expect(de['agentRunStepStatusRunning'], 'Läuft');
    for (final locale in [
      'ar',
      'da',
      'el',
      'fa',
      'he',
      'hi',
      'it',
      'ko',
      'pt',
      'ro',
      'sv',
      'th',
      'tr',
      'uk',
      'vi',
    ]) {
      final arb =
          jsonDecode(File('lib/l10n/app_$locale.arb').readAsStringSync())
              as Map<String, dynamic>;
      expect(arb['currentSpending'], isNot(en['currentSpending']));
    }
  });
}

void _modeTests() {
  group('l10n verifier modes', () {
    late Directory originalDirectory;
    late Directory fixture;

    setUp(() {
      originalDirectory = Directory.current;
      fixture = Directory.systemTemp.createTempSync('verify_l10n_test_');
      Directory.current = fixture;
      Directory(l10nDir).createSync(recursive: true);
      File(identicalAllowlistPath)
        ..createSync(recursive: true)
        ..writeAsStringSync('{"global":[],"locales":{}}');
    });

    tearDown(() {
      Directory.current = originalDirectory;
      fixture.deleteSync(recursive: true);
    });

    test('only strict-pending permits keys missing in every locale', () async {
      _writeArb('en', {
        'zPending': 'Later',
        'greeting': 'Hello',
        'aPending': 'Tomorrow',
      });
      _writeArb('de', {'greeting': 'Hallo'});
      _writeArb('fr', {'greeting': 'Bonjour'});

      final pending = await _runVerifier(L10nVerifier(strictPendingMode: true));
      expect(pending.code, 0);
      expect(
        pending.output,
        contains('Pending translation: 2 keys\n  - aPending\n  - zPending'),
      );
      expect((await _runVerifier(L10nVerifier(strictMode: true))).code, 1);
    });

    test('both strict modes reject partially translated keys', () async {
      _writeArb('en', {'greeting': 'Hello', 'farewell': 'Goodbye'});
      _writeArb('de', {'greeting': 'Hallo', 'farewell': 'Tschüss'});
      _writeArb('fr', {'greeting': 'Bonjour'});

      final pending = await _runVerifier(L10nVerifier(strictPendingMode: true));
      expect(pending.code, 1);
      expect(pending.output, contains('Pending translation: 0 keys'));
      expect((await _runVerifier(L10nVerifier(strictMode: true))).code, 1);
    });

    test('both strict modes reject a locale-only key', () async {
      _writeArb('en', {'greeting': 'Hello'});
      _writeArb('de', {'greeting': 'Hallo', 'orphan': 'Tschüss'});
      _writeArb('fr', {'greeting': 'Bonjour'});

      for (final verifier in [
        L10nVerifier(strictMode: true),
        L10nVerifier(strictPendingMode: true),
      ]) {
        final result = await _runVerifier(verifier);
        expect(result.code, 1);
        expect(result.output, contains('de: 1 extra keys\n    - orphan'));
      }
    });

    test('report mode exits 0 on an order error', () async {
      _writeArb('en', {'beta': 'Second', 'alpha': 'First'});
      _writeArb('de', {'beta': 'Zweiter', 'alpha': 'Erster'});
      final report = await _runVerifier(
        L10nVerifier(reportOnly: true, checkOrder: true),
      );
      expect(report.code, 0);
      expect(report.output, contains('out-of-order'));
      final check = await _runVerifier(L10nVerifier(checkOrder: true));
      expect(check.code, 1);
    });

    test('order check covers locales and composes with strict', () async {
      _writeArb('en', {'alpha': 'First', 'beta': 'Second'});
      _writeArb('de', {'beta': 'Zweiter', 'alpha': 'Erster'});
      final check = await _runVerifier(L10nVerifier(checkOrder: true));
      expect(check.code, 1);
      expect(
        check.output,
        contains('app_de.arb: beta is the first out-of-order key'),
      );
      expect(check.output, contains('(expected alpha; 2 keys out of place)'));

      _writeArb('de', {'alpha': 'First', 'beta': 'Zweiter'});
      expect((await _runVerifier(L10nVerifier(checkOrder: true))).code, 0);
      final combined = await _runVerifier(
        L10nVerifier(checkOrder: true, strictMode: true),
      );
      expect(combined.code, 1);
      expect(combined.output, contains('unapproved English matches: [alpha]'));
    });

    test('sort preserves raw members and is idempotent', () async {
      final entries = [
        r'"Zulu" : "Escaped quotes \" and braces { } and commas , and \u0041"',
        '"@alpha" : {"description": "Keep \\/ and \\u00e9",\r\n\t\t"example": [true, null, {"m": 1.20e+03}]}',
        r'"@@z" : "Last global"',
        r'"@orphan" : {"description":"Standalone"}',
        r'"\u0061lpha" : "First lower-case"',
        r'"@@locale" : "en"',
        r'"@@a" : "First global"',
      ];
      final unsorted = _arbWithFormatting(entries);
      final sorted = _arbWithFormatting([
        entries[5],
        entries[6],
        entries[2],
        entries[0],
        entries[4],
        entries[1],
        entries[3],
      ]);
      final en = File('$l10nDir/app_en.arb')..writeAsStringSync(unsorted);
      final de = File('$l10nDir/app_de.arb');
      de.writeAsStringSync('{"alpha":"E","Zulu":"Z"}');

      final before = await _runVerifier(L10nVerifier(checkOrder: true));
      expect(before.code, 1);
      expect(
        before.output,
        contains('app_en.arb: Zulu is the first out-of-order key'),
      );
      expect((await _runVerifier(L10nVerifier(sortMode: true))).code, 0);
      expect(en.readAsBytesSync(), utf8.encode(sorted));
      expect(de.readAsStringSync(), '{"Zulu":"Z","alpha":"E"}');
      expect((await _runVerifier(L10nVerifier(checkOrder: true))).code, 0);

      final second = await _runVerifier(L10nVerifier(sortMode: true));
      expect(second.code, 0);
      expect(second.output, contains('Sorted 0 of 2 ARB files.'));
      expect(en.readAsBytesSync(), utf8.encode(sorted));
    });
  });
}

String _arbWithFormatting(List<String> members) =>
    '\uFEFF{\r\n\t${members.join(',\r\n\t')}\r\n}\r\n';

void _writeArb(String locale, Map<String, Object> values) {
  File('$l10nDir/app_$locale.arb').writeAsStringSync(jsonEncode(values));
}

Future<({int code, String output})> _runVerifier(L10nVerifier verifier) async {
  final lines = <String>[];
  final code = await runZoned(
    verifier.run,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => lines.add(line),
    ),
  );
  return (code: code, output: lines.join('\n'));
}
