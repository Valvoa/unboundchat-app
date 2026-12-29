// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';

import 'cloud_init_renderer_test.dart' show sample;
import 'connector_cli_fixture.dart';
import '../../../../tool/connector_release.dart' show pinConnectorInstaller;

void main() {
  test('cloud-init pins the same public PEM as the trusted installer', () {
    final rendered = CloudInitRenderer().renderForInspection(
      sample(),
      maxBytes: 32768,
    );
    final files = ((loadYaml(rendered) as YamlMap)['write_files'] as YamlList)
        .cast<YamlMap>();
    final pin = files.singleWhere(
      (file) =>
          file['path'] == '/usr/local/bin/unbound-connector.release-public.pem',
    );
    final installer = pinConnectorInstaller(
      File('connector/packaging/install.sh').readAsStringSync(),
    );
    final installerPin = RegExp(
      r"<<'CONNECTOR_PUBLIC_KEY'\n([\s\S]+?)\nCONNECTOR_PUBLIC_KEY",
    ).firstMatch(installer)!.group(1)!;
    expect(pin['content'], '$installerPin\n');
    expect(pin['owner'], 'root:root');
    expect(pin['permissions'], '0644');
    expect(
      installer,
      contains(
        'install -m 0644 "\$tmp/public.pem" '
        '"\$destination/unbound-connector.release-public.pem"',
      ),
    );
  });

  test('every generated connector invocation matches the pinned CLI parser', () {
    final config =
        loadYaml(
              CloudInitRenderer().renderForInspection(
                sample(),
                maxBytes: 32768,
              ),
            )
            as YamlMap;
    final files = (config['write_files'] as YamlList).cast<YamlMap>();
    final commands = <List<String>>[];
    for (final file in files) {
      // Join shell continuation lines first. The template uses plain, fixed
      // CLI words and paths; shell expressions in CLI arguments need a review.
      final content = (file['content'] as String).replaceAll('\\\n', ' ');
      for (final line in content.split('\n')) {
        if (line.trimLeft().startsWith('#')) continue;
        final invocation = RegExp(
          r'^(?:ExecStart=|\s*)"?(?:/usr/local/bin/)?unbound-connector"?\s+(.+)$',
        ).firstMatch(line);
        if (invocation == null) {
          // Do not silently miss a new runuser/env/compound invocation.
          expect(
            RegExp(
              r'(?:^|\s|=)(?:\S*/)?unbound-connector\s+[a-z-]',
            ).hasMatch(line),
            isFalse,
            reason: 'Unrecognized connector command: $line',
          );
          continue;
        }
        final argv = invocation[1]!
            .replaceAll('"', '')
            .trim()
            .split(RegExp(r'\s+'));
        expect(matchesConnectorParser(argv), isTrue, reason: '$argv');
        commands.add(argv);
      }
    }
    expect(commands, [
      ['serve', '--config', connectorConfigPath],
      [
        'update',
        '--automatic',
        '--system',
        '--config',
        connectorConfigPath,
        '--allow-remote',
      ],
    ]);
    final connectorConfig = files.singleWhere(
      (file) => file['path'] == connectorConfigPath,
    );
    expect(connectorConfig['owner'], 'unbound:unbound');
    expect(connectorConfig['permissions'], '0600');
    expect(jsonDecode(connectorConfig['content'] as String), {
      'dataDir': connectorDataPath,
      'listen': {'host': '127.0.0.1', 'port': 8787},
      'logLevel': 'info',
    });
    final unit =
        files.singleWhere(
              (file) =>
                  file['path'] ==
                  '/etc/systemd/system/unbound-connector.service',
            )['content']
            as String;
    expect(unit, contains('User=unbound\nGroup=unbound\n'));
    expect(unit, contains('Environment=HOME=/home/unbound'));
    expect(unit, contains('ReadWritePaths=$connectorDataPath'));
    expect(unit, isNot(contains('--dev-plaintext')));
  });

  test('the pinned parser rejects every old invocation and unsafe flag', () {
    for (final argv in [
      ['install', '--user', 'unbound'],
      ['install', '--no-start'],
      ['bindings', 'add', '--agent', 'hermes'],
      ['bindings', 'add', '--profile', 'work'],
      ['bindings', 'add', 'work', '--agent-home', '/home/unbound/.hermes'],
      ['bindings', 'add', 'work', '--relay-url', 'ws://127.0.0.1:8787/relay'],
      ['pair', '--bootstrap-file', '/run/unbound-pairing.json'],
      ['serve', '--user'],
      ['install', '--user', '--system'],
      ['pair', '--json'],
      ['serve', '--config', '/x', '--config', '/y'],
    ]) {
      expect(matchesConnectorParser(argv), isFalse, reason: '$argv');
    }
    for (final argv in [
      ['install', '--user'],
      ['install', '--system'],
      ['bindings', 'add', 'work'],
      ['pair', '--config', connectorConfigPath],
      ['--serve'],
    ]) {
      expect(matchesConnectorParser(argv), isTrue, reason: '$argv');
    }
  });
}
