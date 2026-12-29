// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Android release security contract', () {
    late String gradle;
    late String manifest;

    setUpAll(() {
      gradle = File('android/app/build.gradle').readAsStringSync();
      manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
    });

    test('release signing cannot fall back to the debug key', () {
      expect(gradle, isNot(contains('signingConfig = signingConfigs.debug')));
      expect(gradle, contains("tasks.register('validateReleaseSigning')"));
      expect(gradle, contains("it.name ==~ /pre.*ReleaseBuild/"));
      expect(gradle, contains('dependsOn(validateReleaseSigning)'));
      expect(gradle, contains('releaseStoreFile.isFile()'));
      expect(gradle, contains('missingReleaseSigningProperties.isEmpty()'));
    });

    test('flavors preserve public identity and isolate staging debug', () {
      expect(gradle, contains('flavorDimensions "distribution", "backend"'));
      expect(gradle, contains('dimension "distribution"'));
      expect(gradle, contains('dimension "backend"'));
      expect(gradle, contains('applicationIdSuffix ".foss"'));
      expect(gradle, contains('create("public")'));
      expect(gradle, contains('internalStaging {'));
      expect(
        gradle,
        contains(
          "applicationId = internalStagingDefines['UNBOUND_ANDROID_PACKAGE_NAME']",
        ),
      );
      expect(gradle, contains('rejectInternalStagingRelease'));
      expect(
        File('pubspec.yaml').readAsStringSync(),
        isNot(contains('default-flavor')),
      );
    });

    test('internal manifest removes native Sentry startup providers', () {
      final internalManifest = File(
        'android/app/src/internalStaging/AndroidManifest.xml',
      ).readAsStringSync();
      expect(internalManifest, contains('SentryInitProvider'));
      expect(internalManifest, contains('SentryPerformanceProvider'));
      expect(
        internalManifest,
        contains('android:name="io.sentry.ndk.SentryNdkPreloadProvider"'),
      );
      expect(
        internalManifest,
        isNot(contains('io.sentry.android.ndk.SentryNdkPreloadProvider')),
      );
      expect(
        RegExp('tools:node="remove"').allMatches(internalManifest),
        hasLength(3),
      );
    });

    test('clipboard provider requires a URI grant from Android', () {
      final provider = RegExp(
        r'<provider\s+android:name="com\.superlist\.super_native_extensions\.DataProvider"[\s\S]*?/>',
      ).firstMatch(manifest);

      expect(provider, isNotNull);
      expect(provider!.group(0), contains('android:exported="false"'));
      expect(provider.group(0), contains('android:grantUriPermissions="true"'));
    });
  });
}
