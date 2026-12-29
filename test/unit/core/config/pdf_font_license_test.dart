// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/typography.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'font licence assets are read only when notices are requested',
    () async {
      LicenseRegistry.reset();
      addTearDown(LicenseRegistry.reset);
      final requested = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler('flutter/assets', (message) async {
        requested.add(utf8.decode(message!.buffer.asUint8List()));
        return ByteData.sublistView(utf8.encode('Bundled font licence'));
      });
      addTearDown(
        () => messenger.setMockMessageHandler('flutter/assets', null),
      );
      rootBundle.evict('assets/licenses/NotoEmoji-OFL.txt');
      rootBundle.evict('assets/fonts/pdf/OFL.txt');
      addTearDown(() {
        rootBundle.evict('assets/licenses/NotoEmoji-OFL.txt');
        rootBundle.evict('assets/fonts/pdf/OFL.txt');
      });

      AppTypography.registerFontLicenses();
      expect(requested, isEmpty);
      final notices = await LicenseRegistry.licenses.toList();
      expect(notices, hasLength(2));
      expect(requested, [
        'assets/licenses/NotoEmoji-OFL.txt',
        'assets/fonts/pdf/OFL.txt',
      ]);
    },
  );

  test(
    'every bundled PDF fallback has its OFL in the licence registry',
    () async {
      LicenseRegistry.reset();
      addTearDown(LicenseRegistry.reset);
      AppTypography.registerFontLicenses();
      final licenses = await LicenseRegistry.licenses.toList();
      final expectedText = await rootBundle.loadString(
        'assets/fonts/pdf/OFL.txt',
      );
      for (final family in const [
        'Noto Sans Arabic',
        'Noto Sans Hebrew',
        'Noto Sans Devanagari',
        'Noto Sans Thai',
        'Noto Sans SC',
        'Noto Sans KR',
      ]) {
        final notice = licenses.singleWhere(
          (entry) => entry.packages.contains(family),
        );
        expect(notice, isA<LicenseEntryWithLineBreaks>());
        expect((notice as LicenseEntryWithLineBreaks).text, expectedText);
        expect(expectedText, contains('SIL OPEN FONT LICENSE'));
      }
    },
  );
}
