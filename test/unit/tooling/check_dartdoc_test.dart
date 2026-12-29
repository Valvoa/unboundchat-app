// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../tool/check_dartdoc.dart';

void main() {
  late Directory fixtureRoot;

  setUp(() {
    fixtureRoot = Directory.systemTemp.createTempSync('check_dartdoc_test.');
  });

  tearDown(() {
    fixtureRoot.deleteSync(recursive: true);
  });

  File writeFixture(String relativePath, String contents) {
    final file = File(p.join(fixtureRoot.path, relativePath));
    file.parent.createSync(recursive: true);
    return file..writeAsStringSync(contents);
  }

  test('fixture measurement matches the PowerShell target and doc rules', () {
    writeFixture(
      'lib/services/service.dart',
      '/// Covered service.\n'
          'final class CoveredService {}\n'
          '\n'
          '\n'
          '\n'
          'class MissingService {}\n'
          '\n'
          '/// Lowercase public names are matched because PowerShell -match is '
          'case-insensitive.\n'
          'class lowerCaseService {}\n'
          '\n'
          'class _PrivateService {}\n',
    );
    writeFixture(
      'lib/features/chat/data/repositories/repository.dart',
      '/// Repository docs.\n'
          '// One intervening line is allowed.\n'
          '\n'
          'abstract class ChatRepository {}\n'
          '\n'
          '/// Too far away.\n'
          '\n'
          '\n'
          '\n'
          'sealed class UndocumentedRepository {}\n',
    );
    writeFixture(
      'lib/features/chat/presentation/ignored.dart',
      'class IgnoredPresentationClass {}\n',
    );
    writeFixture(
      'lib/services/generated.g.dart',
      'class IgnoredGeneratedClass {}\n',
    );
    writeFixture(
      'lib/services/app_localizations_fake.dart',
      'class IgnoredLocalizationClass {}\n',
    );

    final report = measureDartdocCoverage(fixtureRoot);

    expect(report.totalClasses, 5);
    expect(report.documentedClasses, 3);
    expect(report.coveragePercent, 60.0);
    expect(report.undocumented.map((entry) => entry.name), [
      'UndocumentedRepository',
      'MissingService',
    ]);
    expect(
      report.undocumented.first.path,
      p.join(
        'lib',
        'features',
        'chat',
        'data',
        'repositories',
        'repository.dart',
      ),
    );
  });

  test('CLI verdict preserves the zero-undocumented ratchet', () {
    writeFixture(
      'lib/services/covered.dart',
      '/// Covered.\nclass Covered {}\n',
    );
    final passingOutput = StringBuffer();
    expect(
      runDartdocCheck(const [], root: fixtureRoot, output: passingOutput),
      0,
    );

    writeFixture('lib/services/missing.dart', 'base class Missing {}\n');
    final failingOutput = StringBuffer();
    expect(
      runDartdocCheck(
        const ['--detail'],
        root: fixtureRoot,
        output: failingOutput,
      ),
      1,
    );
    expect(failingOutput.toString(), contains('missing.dart:1 Missing'));
    expect(failingOutput.toString(), contains('REGRESSION'));
  });
}
