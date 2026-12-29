// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:msix/src/appx_manifest.dart';
import 'package:msix/src/configuration.dart';
// The already installed MSIX generator uses these existing transitive packages.
// ignore: depend_on_referenced_packages
import 'package:get_it/get_it.dart';
// ignore: depend_on_referenced_packages
import 'package:cli_util/cli_logging.dart';
import 'package:xml/xml.dart';
import 'package:yaml/yaml.dart';

void main() {
  test('Store package declares only the approved account callback scheme', () {
    final pubspec =
        loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;
    final config = pubspec['msix_config'] as YamlMap;
    expect(config['store'], isTrue);
    expect(config['protocol_activation'], 'unboundchat');
    final build = File('scripts/build_windows.ps1').readAsStringSync();
    expect(build, contains('dart run msix:create --build-windows false'));
    expect(build, isNot(contains('--protocol-activation')));
  });

  test(
    'official MSIX generator emits one exact OS callback declaration',
    () async {
      final stage = await Directory.systemTemp.createTemp(
        'unbound-msix-manifest-',
      );
      GetIt.I.pushNewScope();
      try {
        GetIt.I.registerSingleton<Logger>(Logger.standard());
        final config = Configuration([]);
        // Read the real supported config schema, without validation/build/signing.
        await config.getConfigValues();
        expect(config.protocolActivation.toList(), ['unboundchat']);
        config.buildFilesFolder = stage.path;
        config.executableFileName = 'unboundchat.exe';
        config.architecture ??= 'x64';
        config.languages ??= ['en-US'];
        GetIt.I.registerSingleton<Configuration>(config);
        await AppxManifest().generateAppxManifest();
        final xml = XmlDocument.parse(
          await File('${stage.path}/AppxManifest.xml').readAsString(),
        );
        final protocols = xml.descendants
            .whereType<XmlElement>()
            .where((element) => element.name.local == 'Protocol')
            .toList();
        expect(protocols, hasLength(1));
        expect(protocols.single.getAttribute('Name'), 'unboundchat');
        final extension = protocols.single.parentElement!;
        expect(extension.name.local, 'Extension');
        expect(extension.getAttribute('Category'), 'windows.protocol');
        final application = xml.descendants.whereType<XmlElement>().singleWhere(
          (element) => element.name.local == 'Application',
        );
        expect(application.getAttribute('Executable'), 'unboundchat.exe');
      } finally {
        await GetIt.I.popScope();
        await stage.delete(recursive: true);
      }
    },
  );
}
