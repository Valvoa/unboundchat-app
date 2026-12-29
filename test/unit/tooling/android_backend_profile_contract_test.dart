// SPDX-License-Identifier: MIT
import '../../helpers/deployment_fixtures.dart';

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  late String gradle;
  late String buildTool;

  setUpAll(() {
    gradle = File('android/app/build.gradle').readAsStringSync();
    buildTool = File('tool/build_android.dart').readAsStringSync();
  });

  test('native builds load the same complete profile files as Dart', () {
    expect(gradle, contains("rootProject.file('../config/staging.json')"));
    expect(gradle, contains("getOrElse('../config/production.json')"));
    expect(
      gradle,
      contains(
        "readProfile(rootProject.file('../config/example.json')).keySet()",
      ),
    );
    expect(gradle, contains('values.keySet() != expected.keySet()'));
    expect(
      gradle,
      contains("nativeBackendMarker in ['production', 'internalStaging']"),
    );
    expect(
      gradle,
      contains("ownedDartDefines()['UNBOUND_ANDROID_PACKAGE_NAME']"),
    );
    for (final value in [
      DeploymentFixtures.internalStagingHermesRelayOrigin,
      DeploymentFixtures.internalStagingSupabaseUrl,
      DeploymentFixtures.internalStagingFirebaseProjectId,
      DeploymentFixtures.internalStagingGoogleWebClientId,
    ]) {
      expect(gradle.contains(value), isFalse);
    }
  });

  test('native guard checks duplicates, exact Google input, and debug cert', () {
    expect(gradle, contains("result.containsKey(name)"));
    expect(gradle, contains('googleServicesJsonFiles.get().find'));
    expect(gradle, contains('src/internalStaging/google-services.json'));
    expect(
      gradle,
      contains(
        'task.googleServicesJsonFiles.set([internalStagingGoogleServicesFile])',
      ),
    );
    expect(
      gradle,
      contains(
        "internalStagingDefines['UNBOUND_ANDROID_DEBUG_CERTIFICATE_SHA1']",
      ),
    );
    expect(gradle, contains("hexDigest('SHA-1', certificate.encoded)"));
    expect(gradle, contains('internalStagingNativeOauthClientId'));
    expect(gradle, contains('webClientMatches'));
    expect(gradle, contains('nativeClientMatches'));
    expect(gradle, contains('validateInternalStagingDefinesFile()'));
    expect(gradle, contains('resolve_hermes_build_settings.dart'));
    expect(gradle, contains("rootProject.file('local.properties')"));
    expect(gradle, contains("getProperty('flutter.sdk')"));
    expect(gradle, contains("'dart.exe' : 'dart'"));
    expect(gradle, contains("'--environment=staging'"));
    expect(gradle, contains("'--artifact=internal'"));
    expect(gradle, contains('maxCapturedOutputBytes = 4096'));
    expect(
      gradle,
      contains('Internal Android fixed backend profile validation failed.'),
    );
    expect(
      gradle.indexOf('validateInternalStagingDefinesFile()'),
      lessThan(gradle.indexOf('validateInternalStagingDartProfile()')),
    );
  });

  test('internal guard rejects injected signing overrides only there', () {
    final publicGuardStart = gradle.indexOf(
      "def validatePublicBackendProfile = tasks.register(",
    );
    final internalGuardStart = gradle.indexOf(
      "def validateInternalStagingBackendProfile = tasks.register(",
    );
    final internalGuardEnd = gradle.indexOf(
      "def rejectInternalStagingRelease = tasks.register(",
    );
    expect(publicGuardStart, greaterThanOrEqualTo(0));
    expect(internalGuardStart, greaterThan(publicGuardStart));
    expect(internalGuardEnd, greaterThan(internalGuardStart));

    final publicGuard = gradle.substring(publicGuardStart, internalGuardStart);
    final internalGuard = gradle.substring(
      internalGuardStart,
      internalGuardEnd,
    );
    expect(publicGuard, isNot(contains('android.injected.signing.')));
    expect(internalGuard, contains('project.properties.keySet().any'));
    expect(internalGuard, contains("startsWith('android.injected.signing.')"));
    expect(
      internalGuard,
      contains('Internal Android signing overrides are not supported.'),
    );
    expect(internalGuard, contains('android.signingConfigs.debug'));
    expect('android.injected.signing.'.allMatches(gradle), hasLength(2));
  });

  test('public flavor uses legal Groovy syntax', () {
    expect(gradle, contains('create("public")'));
    expect(
      gradle,
      isNot(contains(RegExp(r'^\s*public\s*\{', multiLine: true))),
    );
  });

  test('wrapper passes one ignored file without printing its values', () {
    expect(buildTool, contains('config/staging.json'));
    expect(buildTool, isNot(contains('UNBOUND_SUPABASE_PUBLISHABLE_KEY=')));
  });

  test('every Flutter mode is guarded before native work', () {
    for (final mode in ['Debug', 'Profile', 'Release']) {
      expect(gradle, contains("'prePlayPublic${mode}Build'"), reason: mode);
      expect(
        gradle,
        contains("'compileFlutterBuildPlayPublic$mode'"),
        reason: mode,
      );
      expect(
        gradle,
        contains("'processPlayPublic${mode}GoogleServices'"),
        reason: mode,
      );
    }
    expect(gradle, contains("'prePlayInternalStagingDebugBuild'"));
    expect(gradle, contains("'compileFlutterBuildPlayInternalStagingDebug'"));
    expect(gradle, contains("'processPlayInternalStagingDebugGoogleServices'"));
    expect(gradle, contains("task.name.contains('InternalStagingProfile')"));
    expect(gradle, contains("task.name.contains('InternalStagingRelease')"));
  });

  test('internal release, profile, bundle, and mixed profiles stay closed', () {
    expect(gradle, contains('rejectInternalStagingRelease'));
    expect(gradle, contains("task.name.contains('InternalStagingRelease')"));
    expect(gradle, contains('internalStagingDebugBundleEntryTasks'));
    expect(gradle, contains('mustRunAfter(rejectInternalStagingRelease)'));
    final compilerGuardStart = gradle.indexOf(
      'gradle.taskGraph.whenReady { graph ->',
    );
    final compilerGuardEnd = gradle.indexOf(
      "def validatePublicBackendProfile = tasks.register(",
    );
    expect(compilerGuardStart, greaterThanOrEqualTo(0));
    expect(compilerGuardEnd, greaterThan(compilerGuardStart));
    final compilerGuard = gradle.substring(
      compilerGuardStart,
      compilerGuardEnd,
    );
    expect(compilerGuard, contains('gradle.startParameter.taskNames !='));
    expect(
      compilerGuard,
      contains("[':app:verifyPublicReleaseNativeCompile']"),
    );
    expect(
      gradle.substring(0, compilerGuardStart) +
          gradle.substring(compilerGuardEnd),
      isNot(contains("[':app:verifyPublicReleaseNativeCompile']")),
    );
    expect(compilerGuard, contains('packaging is forbidden.'));
    expect(compilerGuard, contains('graph.allTasks.find'));
    expect(
      gradle,
      isNot(contains("task.name.toLowerCase().contains('bundle')")),
    );
    expect(gradle, contains('validatePublicDartProfile'));
    expect(gradle, contains('Public Android flavor cannot use internal'));
    // Public may carry Hermes off or production; staging stays internal-only.
    expect(
      gradle,
      contains("marker != 'production' && marker != 'unconfigured'"),
    );
    expect(gradle, isNot(contains("hermes == 'staging'")));
  });

  test(
    'keyless public Google tasks are configured after plugin registration',
    () {
      final earlyConfigurationStart = gradle.indexOf(
        'tasks.configureEach { task ->',
      );
      final lateConfigurationStart = gradle.indexOf(
        "pluginManager.withPlugin('com.google.gms.google-services')",
      );
      final lateConfigurationEnd = gradle.indexOf(
        "tasks.matching {\n    it.name == "
        "'processPlayInternalStagingDebugGoogleServices'",
      );
      expect(earlyConfigurationStart, greaterThanOrEqualTo(0));
      expect(lateConfigurationStart, greaterThan(earlyConfigurationStart));
      expect(lateConfigurationEnd, greaterThan(lateConfigurationStart));

      final earlyConfiguration = gradle.substring(
        earlyConfigurationStart,
        lateConfigurationStart,
      );
      final lateConfiguration = gradle.substring(
        lateConfigurationStart,
        lateConfigurationEnd,
      );
      expect(
        earlyConfiguration,
        isNot(contains('missingGoogleServicesStrategy.set(')),
      );
      expect(
        lateConfiguration,
        contains(
          'androidComponents.onVariants(androidComponents.selector().all())',
        ),
      );
      expect(
        lateConfiguration,
        contains(
          '"process\${variant.name.capitalize()}GoogleServices".toString()',
        ),
      );
      expect(
        lateConfiguration,
        contains('if (taskName in publicGoogleServicesTasks)'),
      );
      expect(lateConfiguration, contains('tasks.named(taskName).configure'));
      expect(
        lateConfiguration,
        contains("enumConstants.find { it.name() == 'IGNORE' }"),
      );
      expect(gradle, isNot(contains('missingGoogleServicesStrategy =')));
    },
  );

  test('only public Google tasks use IGNORE and keep stale cleanup', () {
    final publicTasksStart = gradle.indexOf(
      'def publicGoogleServicesTasks = [',
    );
    final publicTasksEnd = gradle.indexOf(
      'def internalStagingDebugProfileTasks = [',
    );
    expect(publicTasksStart, greaterThanOrEqualTo(0));
    expect(publicTasksEnd, greaterThan(publicTasksStart));

    final publicTasks = gradle.substring(publicTasksStart, publicTasksEnd);
    final configuredTaskNames = RegExp(
      r"'([^']+)'",
    ).allMatches(publicTasks).map((match) => match.group(1)).toList();
    expect(configuredTaskNames, [
      'processPlayPublicDebugGoogleServices',
      'processPlayPublicProfileGoogleServices',
      'processPlayPublicReleaseGoogleServices',
      'processPlayPublicNativeVerificationGoogleServices',
    ]);
    expect(
      "enumConstants.find { it.name() == 'IGNORE' }".allMatches(gradle),
      hasLength(1),
    );
    expect(gradle, contains('task.outputDirectory.get().asFile'));
    expect(gradle, contains('project.delete(outputDirectory)'));
  });
}
