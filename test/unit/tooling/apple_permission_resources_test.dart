// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

void main() {
  final arbs = Directory('lib/l10n').listSync().whereType<File>().where(
    (file) => RegExp(r'app_.+\.arb$').hasMatch(file.path),
  );
  final translations = <String, String>{
    for (final file in arbs)
      p.basenameWithoutExtension(file.path).substring(4):
          (jsonDecode(file.readAsStringSync())
                  as Map<String, dynamic>)['nativeMicrophonePurpose']
              as String,
  };

  for (final platform in ['ios', 'macos']) {
    test(
      '$platform microphone purpose is concrete and all native locales match ARB',
      () {
        final base = _plist('$platform/Runner/Info.plist');
        expect(base['NSMicrophoneUsageDescription'], translations['en']);
        expect(translations['en'], contains('spoken question'));
        expect(translations['en'], isNot(contains('Hermes')));
        final paths = <String>{};
        for (final entry in translations.entries) {
          final locale = _nativeLocale(entry.key);
          final file = File('$platform/Runner/$locale.lproj/InfoPlist.strings');
          paths.add(file.path);
          expect(file.existsSync(), isTrue, reason: file.path);
          final match = RegExp(
            r'^"NSMicrophoneUsageDescription" = (".*");$',
            multiLine: true,
          ).firstMatch(file.readAsStringSync());
          expect(match, isNotNull, reason: file.path);
          final text = jsonDecode(match!.group(1)!) as String;
          expect(text, entry.value, reason: file.path);
          expect(text.trim(), isNotEmpty);
          expect(text, isNot(contains('[TODO')));
          if (entry.key != 'en') expect(text, isNot(translations['en']));
        }
        final actual = Directory('$platform/Runner')
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => p.basename(file.path) == 'InfoPlist.strings')
            .map((file) => file.path)
            .toSet();
        expect(actual, paths);
      },
    );

    test(
      '$platform Xcode includes every localization in Runner resources with valid paths',
      () {
        final project = File(
          '$platform/Runner.xcodeproj/project.pbxproj',
        ).readAsStringSync();
        final blocks = <String, String>{
          for (final match in RegExp(
            r'^\t\t([A-F0-9]{24}) /\*[^\n]*\*/ = \{\n([\s\S]*?)^\t\t\};',
            multiLine: true,
          ).allMatches(project))
            match.group(1)!: match.group(2)!,
        };
        final group = RegExp(
          r'([A-F0-9]{24}) /\* InfoPlist.strings \*/ = \{\n',
        ).firstMatch(project)!.group(1)!;
        final body = blocks[group]!;
        expect(body, contains('isa = PBXVariantGroup;'));
        final refs = RegExp(
          r'([A-F0-9]{24}) /\* ([^*]+) \*/,',
        ).allMatches(body).toList();
        expect(
          refs.map((match) => match.group(2)).toSet(),
          translations.keys.map(_nativeLocale).toSet(),
        );
        String directory(String id, [Set<String> visited = const {}]) {
          expect(visited.contains(id), isFalse, reason: 'Xcode group cycle');
          final value = blocks[id]!;
          final parents = blocks.entries
              .where(
                (entry) =>
                    entry.value.contains('isa = PBXGroup;') &&
                    RegExp('$id /\\*[^\\n]+\\*/,').hasMatch(entry.value),
              )
              .toList();
          expect(parents.length, lessThanOrEqualTo(1));
          final parent = parents.isEmpty
              ? platform
              : directory(parents.single.key, {...visited, id});
          final path = RegExp(
            r'^\t\t\tpath = "?([^";]+)"?;',
            multiLine: true,
          ).firstMatch(value)?.group(1);
          return path == null ? parent : p.normalize(p.join(parent, path));
        }

        for (final ref in refs) {
          final entry = RegExp(
            '${ref.group(1)} /\\*[^\\n]*\\*/ = \\{([^\\n]+)\\};',
          ).firstMatch(project)!.group(1)!;
          final path = RegExp(
            r'path = "([^"]+)";',
          ).firstMatch(entry)!.group(1)!;
          expect(
            p.normalize(p.join(directory(group), path)),
            '$platform/Runner/${ref.group(2)}.lproj/InfoPlist.strings',
          );
        }
        final resource = RegExp(
          '([A-F0-9]{24}) /\\* InfoPlist.strings in Resources \\*/ = \\{isa = PBXBuildFile; fileRef = $group',
        ).firstMatch(project)!.group(1)!;
        final phases = blocks.entries
            .where(
              (entry) =>
                  entry.value.contains('isa = PBXResourcesBuildPhase;') &&
                  entry.value.contains(resource),
            )
            .toList();
        expect(phases, hasLength(1));
        final runner = blocks.values.singleWhere(
          (value) =>
              value.contains('isa = PBXNativeTarget;') &&
              RegExp(r'^\t\t\tname = Runner;', multiLine: true).hasMatch(value),
        );
        expect(runner, contains(phases.single.key));
        final regions = RegExp(
          r'knownRegions = \(([\s\S]*?)\);',
        ).firstMatch(project)!.group(1)!;
        for (final locale in translations.keys.map(_nativeLocale)) {
          expect(regions, contains('"$locale",'));
        }
      },
    );
  }

  test(
    'Mac camera permission removed, microphone/network/server retained, iOS camera intact',
    () {
      expect(
        _plist('macos/Runner/Info.plist'),
        isNot(contains('NSCameraUsageDescription')),
      );
      expect(
        _plist('ios/Runner/Info.plist')['NSCameraUsageDescription'],
        isNotEmpty,
      );
      for (final name in ['Release', 'DebugProfile']) {
        final permissions = _plist('macos/Runner/$name.entitlements');
        expect(
          permissions,
          isNot(contains('com.apple.security.device.camera')),
        );
        expect(permissions['com.apple.security.device.audio-input'], 'true');
        expect(permissions['com.apple.security.network.client'], 'true');
        if (name == 'DebugProfile') {
          expect(permissions['com.apple.security.network.server'], 'true');
        }
      }
    },
  );

  test(
    'Apple export answer and visible name match, unused speech key absent',
    () {
      final mac = _plist('macos/Runner/Info.plist');
      final ios = _plist('ios/Runner/Info.plist');

      expect(mac['ITSAppUsesNonExemptEncryption'], 'false');
      expect(ios['ITSAppUsesNonExemptEncryption'], 'false');
      expect(mac['CFBundleDisplayName'], 'UnboundChat');
      expect(ios['CFBundleDisplayName'], 'UnboundChat');
      expect(ios, isNot(contains('NSSpeechRecognitionUsageDescription')));
    },
  );
}

String _nativeLocale(String locale) => switch (locale) {
  'zh' => 'zh-Hans',
  'zh_TW' => 'zh-Hant',
  _ => locale,
};

Map<String, String> _plist(String path) {
  final elements = XmlDocument.parse(
    File(path).readAsStringSync(),
  ).findAllElements('dict').first.childElements.toList();
  return {
    for (var index = 0; index < elements.length; index += 2)
      elements[index].innerText: elements[index + 1].name.local == 'string'
          ? elements[index + 1].innerText
          : elements[index + 1].name.local,
  };
}
