// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';

import 'build_android.dart' show androidFlutterFlavor;

const _usageError =
    'Use --environment=off|staging|production '
    '--artifact=development|internal|store [--dart-defines-only] '
    '[--guest-admission=true|false].';

void main(List<String> arguments) {
  try {
    final output = resolveHermesBuildSettingsArguments(arguments);
    for (final line in output) {
      stdout.writeln(line);
    }
  } on FormatException {
    stderr.writeln('ERROR: $_usageError');
    exitCode = 2;
  } on HermesBuildSettingsException catch (error) {
    stderr.writeln('ERROR: ${error.safeMessage}');
    exitCode = 2;
  } on BackendBuildProfileException catch (error) {
    stderr.writeln('ERROR: ${error.safeMessage}');
    exitCode = 2;
  } on FileSystemException {
    stderr.writeln('ERROR: The Android backend profile file is unavailable.');
    exitCode = 2;
  }
}

/// Parses the resolver CLI without writing partial output on failure.
List<String> resolveHermesBuildSettingsArguments(List<String> arguments) {
  final guest = guestAdmissionBuildArguments(arguments);
  HermesBuildEnvironment? environment;
  HermesArtifactClass? artifact;
  var sawEnvironment = false;
  var sawArtifact = false;
  String? definesFilePath;
  var dartDefinesOnly = false;

  for (final argument in guest.arguments) {
    if (argument == '--dart-defines-only') {
      if (dartDefinesOnly) throw const FormatException(_usageError);
      dartDefinesOnly = true;
      continue;
    }
    if (argument.startsWith('--environment=')) {
      if (sawEnvironment) throw const FormatException(_usageError);
      sawEnvironment = true;
      environment = HermesBuildEnvironment.tryParse(
        argument.substring('--environment='.length),
      );
      if (environment == null) throw const FormatException(_usageError);
      continue;
    }
    if (argument.startsWith('--artifact=')) {
      if (sawArtifact) throw const FormatException(_usageError);
      sawArtifact = true;
      artifact = HermesArtifactClass.tryParse(
        argument.substring('--artifact='.length),
      );
      if (artifact == null) throw const FormatException(_usageError);
      continue;
    }
    if (argument.startsWith('--defines-file=')) {
      if (definesFilePath != null) throw const FormatException(_usageError);
      definesFilePath = argument.substring('--defines-file='.length);
      if (definesFilePath.isEmpty ||
          definesFilePath.trim() != definesFilePath) {
        throw const FormatException(_usageError);
      }
      continue;
    }
    throw const FormatException(_usageError);
  }

  if (environment == null || artifact == null) {
    throw const FormatException(_usageError);
  }
  if (environment == HermesBuildEnvironment.staging &&
      definesFilePath == null) {
    throw const FormatException(_usageError);
  }
  definesFilePath ??= environment == HermesBuildEnvironment.staging
      ? 'config/staging.json'
      : 'config/production.json';
  final backendProfile = BackendBuildProfile.validateDefinesFile(
    File(definesFilePath).readAsStringSync(),
    flutterAppFlavor: environment == HermesBuildEnvironment.staging
        ? BackendBuildProfile.internalStagingFlutterFlavor
        : BackendBuildProfile.publicFlutterFlavor,
  );
  final settings = HermesBuildSettings.resolve(
    environment: environment,
    artifact: artifact,
    backendProfile: backendProfile,
    definesFilePath: definesFilePath,
    guestAdmission: guest.enabled,
  );
  return dartDefinesOnly
      ? settings.dartDefineArguments
      : [
          '--flavor',
          androidFlutterFlavor(settings.flutterFlavor),
          ...settings.dartDefineArguments,
        ];
}
