// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import '../../support/account_erasure_boundary.dart';

const _cleanupPath =
    'lib/features/self_hosted/data/repositories/'
    'self_hosted_endpoint_repository.dart';

const _recordUses = [
  '$intentPath#$intentType.clear:delete',
  '$intentPath#$intentType.create:write',
  '$intentPath#$intentType.read:read',
];

void main() {
  _recordTests();
  _boundaryTests();
  _boundaryFixtureTests();
}

void _recordTests() {
  test('binding distinguishes the record from an unrelated field', () async {
    const unrelated = '''
class AnotherStore {
  static const _key = 'some_other_record';
  final FlutterSecureStorage storage = FlutterSecureStorage();
  void create() => storage.write(key: _key, value: '');
}
''';
    await withFixture({'lib/intent.dart': _goodIntent + unrelated}, (
      resolver,
    ) async {
      expect(await boundUses(resolver, 'lib/intent.dart'), _fixtureUses);
    });
  });

  test('a bound-field write and an alias both change the access pin', () async {
    for (final additional in [
      "void replace() => storage.write(key: _key, value: '');",
      "void replace() { final alias = _key; storage.write(key: alias, value: ''); }",
    ]) {
      final sources = {
        'lib/intent.dart': _goodIntent.replaceFirst('/* extra */', additional),
      };
      await withFixture(sources, (resolver) async {
        final uses = await boundUses(resolver, 'lib/intent.dart');
        expect(uses, isNot(_fixtureUses));
        expect(
          uses,
          contains(startsWith('lib/intent.dart#$intentType.replace:')),
        );
      });
    }
  });

  test('a qualified record access is resolved in its declared part', () async {
    const partPath = 'lib/extra.dart';
    await withFixture(
      {
        'lib/intent.dart': _goodIntent.replaceFirst(
          '/* parts */',
          "part 'extra.dart';",
        ),
        partPath:
            '''
part of 'intent.dart';
void replace(FlutterSecureStorage storage) =>
    storage.write(key: $intentType._key, value: '');
''',
      },
      (resolver) async {
        expect(
          await boundUses(resolver, 'lib/intent.dart'),
          contains('$partPath#replace:write'),
        );
      },
    );
  });

  test('a second literal is detected outside the declaring library', () {
    expect(
      literalPaths({
        'lib/intent.dart': _goodIntent,
        'lib/extra.dart': "const external = '$recordKey';",
      }),
      ['lib/extra.dart', 'lib/intent.dart'],
    );
  });
}

void _boundaryTests() {
  test(
    'record access, Dart mutation paths and native boundaries match review',
    () async {
      final sources = dartSources();
      final root = Directory.current.absolute.path;
      await withResolver(root, const {}, (resolver) async {
        final dartReview = checkDartPins(await dartEvidence(resolver, sources));
        expect(dartReview, isEmpty, reason: dartReview.join('\n'));
        expect(literalPaths(sources), [intentPath]);
        expect(await boundUses(resolver, intentPath), _recordUses);
      });
      final nativeRows = <String>[];
      final actualNative = nativeEvidence(
        nativeSources(),
        classifications: nativeRows,
      );
      expect(nativeRows..sort(), _reviewedNativeRows);
      expect(actualNative, _reviewedNative);
    },
    timeout: const Timeout(Duration(minutes: 7)),
  );

  test(
    'an unclassified native mutation is found without the record literal',
    () {
      const path = 'ios/Runner/NewStore.swift';
      expect(
        nativeEvidence({
          path: '''
import Security
func erase(_ query: CFDictionary) {
  SecItemDelete(query)
}
''',
        }).keys,
        [path],
      );
    },
  );
}

void _boundaryFixtureTests() {
  test('a refresh never keeps the approval of a changed digest', () async {
    const checked = '''
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
void reconcile(FlutterSecureStorage storage, List<String> journal) {
  for (final key in journal) {
    if (!key.startsWith('self_hosted_key_')) continue;
    storage.delete(key: key);
  }
}
''';
    final unchecked = checked.replaceFirst(
      "    if (!key.startsWith('self_hosted_key_')) continue;\n",
      '',
    );
    Future<Map<String, DartBoundarySite>> inspect(String source) {
      final sources = {_cleanupPath: source};
      return withFixture(
        sources,
        (resolver) => dartEvidence(resolver, sources),
      );
    }

    const id = '$_cleanupPath#reconcile#1';
    final reviewed = await inspect(checked);
    final changed = await inspect(unchecked);
    expect(changed[id]!.classifications, reviewed[id]!.classifications);
    expect(changed[id]!.digest, isNot(reviewed[id]!.digest));

    final directory = Directory.systemTemp.createTempSync('erasure_pins_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final fixture = File(
      '${directory.path}/${_cleanupPath.replaceAll('/', '__')}.json',
    );
    List<String> check(
      Map<String, DartBoundarySite> sites, {
      bool update = false,
    }) => checkDartPins(sites, update: update, fixturesPath: directory.path);
    Map<String, Object?> pin() =>
        (jsonDecode(fixture.readAsStringSync()) as Map<String, Object?>)[id]!
            as Map<String, Object?>;
    void classify() {
      final pins =
          jsonDecode(fixture.readAsStringSync()) as Map<String, Object?>;
      (pins[id]! as Map<String, Object?>)['classifications'] =
          reviewed[id]!.classifications;
      fixture.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(pins)}\n',
      );
    }

    // A new site starts as a placeholder that fails until it is classified.
    expect(check(reviewed, update: true), [startsWith('review | $id')]);
    expect(pin()['classifications'], 'review');
    expect(check(reviewed), [startsWith('review | $id')]);
    classify();
    expect(check(reviewed), isEmpty);
    expect(check(reviewed, update: true), isEmpty);
    expect(pin()['classifications'], reviewed[id]!.classifications);

    // The guard is removed. An ordinary run reports the digest; a refresh
    // records the new digest but sends the site back to review.
    expect(check(changed), [startsWith('Digest changed | $id')]);
    expect(check(changed, update: true), [startsWith('review | $id')]);
    expect(pin()['digest'], changed[id]!.digest);
    expect(pin()['classifications'], 'review');
    expect(check(changed), [startsWith('review | $id')]);
    expect(check(changed, update: true), [startsWith('review | $id')]);
    expect(pin()['classifications'], 'review');

    // Only an explicit classification approves the changed evidence.
    classify();
    expect(check(changed), isEmpty);
  });

  test(
    'pin fixtures checked out with CRLF line endings are accepted',
    () async {
      const source = '''
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
void erase(FlutterSecureStorage storage) => storage.delete(key: 'synthetic');
''';
      const path = 'lib/crlf.dart';
      final sources = {path: source};
      final sites = await withFixture(
        sources,
        (resolver) => dartEvidence(resolver, sources),
      );
      final directory = Directory.systemTemp.createTempSync('erasure_pins_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final fixture = File('${directory.path}/lib__crlf.dart.json');
      final first = checkDartPins(
        sites,
        update: true,
        fixturesPath: directory.path,
      );
      fixture.writeAsStringSync(
        fixture.readAsStringSync().replaceAll('\n', '\r\n'),
      );
      expect(
        checkDartPins(sites, update: false, fixturesPath: directory.path),
        first,
      );
    },
  );

  test(
    'an imported channel sent through ServicesBinding requires review',
    () async {
      const path = 'lib/messenger.dart';
      const sources = {
        'lib/channels.dart': "const channel = 'synthetic.channel';",
        path: '''
import 'package:flutter/services.dart';
import 'channels.dart';
void transmit() =>
    ServicesBinding.instance.defaultBinaryMessenger.send(channel, null);
''',
      };
      await withFixture(sources, (resolver) async {
        expect(
          (await dartEvidence(resolver, sources)).keys,
          contains('$path#transmit#1'),
        );
      });

      // Keep the same source fixture with its imported binding absent from
      // the analyzer projection to exercise the unclassified channel path.
      await withFixture({path: sources[path]!}, (resolver) async {
        final sites = await dartEvidence(resolver, sources);
        expect(sites.keys, ['$path#transmit#1']);
        final site = sites.values.single;
        expect(site.member, 'send');
        expect(site.classifications, ['unresolved messenger channel']);
      });
    },
  );

  test(
    'a native secret-storage delegate with a supplied key requires review',
    () {
      const path = 'linux/runner/keyring_delegate.cc';
      final review = <String>[];
      expect(
        nativeEvidence({
          path: '''
void persist(SecretStorage& storage, const char* key) {
  storage.addItem(key, "synthetic");
}
''',
        }, classifications: review).keys,
        contains(path),
      );
      expect(review, [
        '$path:1 | SecretStorage | native secret-storage type',
        '$path:2 | addItem | native keyring write',
      ]);
    },
  );

  test(
    'changing a key returned two calls away changes the writer pin',
    () async {
      const path = 'lib/key_chain.dart';
      const source = '''
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
String inner() => 'first_synthetic_key';
String outer() => inner();
void erase(FlutterSecureStorage storage) => storage.delete(key: outer());
''';
      const id = '$path#erase#1';
      Future<DartBoundarySite> inspect(String text) {
        final sources = {path: text};
        return withFixture(sources, (resolver) async {
          final sites = await dartEvidence(resolver, sources);
          expect(sites.keys, [id]);
          return sites[id]!;
        });
      }

      final reviewed = await inspect(source);
      final changed = await inspect(
        source.replaceFirst('first_synthetic_key', 'second_synthetic_key'),
      );
      expect(reviewed.classifications, ['recursive key dependencies']);
      expect(changed.classifications, reviewed.classifications);
      expect(changed.callDigest, reviewed.callDigest);
      expect(changed.digest, isNot(reviewed.digest));
    },
  );

  test(
    'an unchecked journal delete changes the reviewed call evidence',
    () async {
      const checked = '''
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
void reconcile(FlutterSecureStorage storage, List<String> journal) {
  for (final key in journal) {
    if (!key.startsWith('self_hosted_key_')) continue;
    storage.delete(key: key);
  }
}
''';
      final unchecked = checked.replaceFirst(
        "    if (!key.startsWith('self_hosted_key_')) continue;\n",
        '',
      );
      Future<Map<String, DartBoundarySite>> inspect(String source) {
        final sources = {_cleanupPath: source};
        return withFixture(
          sources,
          (resolver) => dartEvidence(resolver, sources),
        );
      }

      final reviewed = await inspect(checked);
      const id = '$_cleanupPath#reconcile#1';
      expect(reviewed.keys, [id]);
      expect(
        (await inspect(unchecked))[id]!.digest,
        isNot(reviewed[id]!.digest),
      );
    },
  );

  test('a new plugin sink is found without the record literal', () async {
    const path = 'lib/new_sink.dart';
    for (final (source, member, type) in [
      (
        '''
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
void erase(String key) {
  final platform = FlutterSecureStoragePlatform.instance;
  final delete = platform.delete;
  delete(key: key, options: {});
}
''',
        'delete',
        'FlutterSecureStoragePlatform',
      ),
      (
        '''
import 'package:flutter/services.dart';
const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
void erase(String method, String key) =>
    channel.invokeMethod<void>(method, {'key': key});
''',
        'invokeMethod',
        'MethodChannel',
      ),
    ]) {
      final sources = {path: source};
      expect(literalPaths(sources), isEmpty);
      await withFixture(sources, (resolver) async {
        final unit = await resolver.unit(path);
        final bindings = nodes<SimpleIdentifier>(unit)
            .where((id) => id.name == member)
            .map((id) => id.element?.enclosingElement?.displayName);
        expect(bindings, contains(type));
        final sites = await dartEvidence(resolver, sources);
        expect(sites.values.map((site) => site.path).toSet(), {path});
        expect(sites.keys, contains('$path#erase#1'));
        expect(sites['$path#erase#1']!.member, member);
      });
    }
  });

  test('a changed key source behind the same call requires review', () async {
    const path = 'lib/forward.dart';
    const source = r'''
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
const prefix = 'reviewed_prefix_';
String scoped(String id) => '$prefix$id';
abstract class Store {
  void forward(String key);
}
class PlatformStore implements Store {
  final storage = const FlutterSecureStorage();
  @override
  void forward(String key) {
    storage.delete(key: key);
  }
}
void erase(Store store, String id) {
  store.forward(scoped(id));
}
''';
    Future<Map<String, DartBoundarySite>> inspect(String text) {
      final sources = {path: text};
      return withFixture(
        sources,
        (resolver) => dartEvidence(resolver, sources),
      );
    }

    final reviewed = await inspect(source);
    const id = '$path#erase#1';
    expect(reviewed.values.map((site) => site.path).toSet(), {path});
    expect(reviewed.keys, contains(id));
    final changed = await inspect(
      source.replaceFirst('reviewed_prefix_', 'new_prefix_'),
    );
    expect(changed.keys, unorderedEquals(reviewed.keys));
    expect(changed[id]!.digest, isNot(reviewed[id]!.digest));
  });
}

const _goodIntent =
    '''
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
/* parts */
class $intentType {
  static const _key = '$recordKey';
  final FlutterSecureStorage storage = FlutterSecureStorage();
  void read() => storage.read(key: _key);
  void create() => storage.write(key: _key, value: '');
  void clear() => storage.delete(key: _key);
  /* extra */
}
''';

final _fixtureUses = [
  for (final access in _recordUses)
    access.replaceFirst(intentPath, 'lib/intent.dart'),
];

const _reviewedNativeRows = <String>[
  'android/app/src/foss/kotlin/com/marko/unboundchat/hermes/HermesUnifiedPushStore.kt:19 | KeyStore | native secret-storage type',
  'android/app/src/foss/kotlin/com/marko/unboundchat/hermes/HermesUnifiedPushStore.kt:8 | KeyStore | native secret-storage type',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesPreviewStore.kt:17 | KeyStore | native secret-storage type',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesPreviewStore.kt:598 | KeyStore | native secret-storage type',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesPreviewStore.kt:598 | deleteEntry | native keyring write',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesPreviewStore.kt:602 | KeyStore | native secret-storage type',
  'linux/secure_storage/Secret.hpp:102 | SecretService | native secret-storage type',
  'linux/secure_storage/Secret.hpp:110 | SecretCollection | native secret-storage type',
  'linux/secure_storage/Secret.hpp:13 | SecretStorage | native secret-storage type',
  'linux/secure_storage/Secret.hpp:18 | SecretSchema | native secret-storage type',
  'linux/secure_storage/Secret.hpp:24 | SecretStorage | native secret-storage type',
  'linux/secure_storage/Secret.hpp:39 | addItem | native keyring write',
  'linux/secure_storage/Secret.hpp:42 | storeToKeyring | native keyring write',
  'linux/secure_storage/Secret.hpp:56 | deleteKeyring | native keyring write',
  'linux/secure_storage/Secret.hpp:58 | storeToKeyring | native keyring write',
  'linux/secure_storage/Secret.hpp:61 | storeToKeyring | native keyring write',
  'linux/secure_storage/Secret.hpp:64 | secret_password_storev_sync | native keyring write',
  'linux/secure_storage/flutter_secure_storage_linux_plugin.cc:24 | SecretStorage | native secret-storage type',
  'linux/secure_storage/flutter_secure_storage_linux_plugin.cc:53 | addItem | native keyring write',
  'linux/secure_storage/flutter_secure_storage_linux_plugin.cc:62 | storeToKeyring | native keyring write',
  'linux/secure_storage/flutter_secure_storage_linux_plugin.cc:65 | deleteKeyring | native keyring write',
];

// Native entries pin the surrounding code, including channel dispatch, key definitions and forwarding.
const _reviewedNative = <String, String>{
  'android/app/src/foss/kotlin/com/marko/unboundchat/hermes/HermesUnifiedPushStore.kt':
      '555239db249589f2ff5a188d14d3e46b9d9d125254f3f18640e6c8e4d48eab86',
  'android/app/src/main/kotlin/com/marko/unboundchat/DatabaseKeyDurabilityChannel.kt':
      '6208a6674b203b64f5ed9b6706ba60d039281164d3411136df56a398a0dd3d6b',
  'android/app/src/main/kotlin/com/marko/unboundchat/RenderModeChannel.kt':
      'c2e8051e2d2a3681788fbdd296f5e2e9f781a162dd76c302068ac47bc138050f',
  'android/app/src/main/kotlin/com/marko/unboundchat/RenderModePreferences.kt':
      '6da87890fe732af5ae5e1ed93b701eb5b2fd7f034a1a357cc8458360a72c6842',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesAndroidFcmNative.kt':
      'db5bf46e75b5096da43a6ec383d4b6fe3337e1dd721e82a19aa252a90398288c',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesDirectBoot.kt':
      'e0662bd8b4ef7c16ab7c0a480ee8dfd3b71b449c68742e363946d58c3a8e2202',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesPreviewStore.kt':
      '7316d3c12c576f43d591431eb423f4b4e1416b620598f9b6a0954ffed6f647b4',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesWakeDiagnostics.kt':
      '3b837acfa43a327ada79804ce59515348310b60fa332c4de9f19f6e113e29292',
  'android/app/src/main/kotlin/com/marko/unboundchat/hermes/ServerAlertWorker.kt':
      '838073b9730129180a32bf2997a2da226a3d1675d71ebe9c3e38019ce3ebe9fa',
  'linux/flutter/generated_plugin_registrant.cc':
      '52320f0187dad1192f24cb0862a784317b18388877769b23d20679f18d529c33',
  'linux/secure_storage/Secret.hpp':
      '68c5dd54cf3f78f154b9b757afddcf455a0cebe2d8fcc1740673a7d2c4b7c01e',
  'linux/secure_storage/flutter_secure_storage_linux_plugin.cc':
      '15b743172f7ac63510ff437439f3701ad9c5f7b9294fbf7a9cf3ab13f249732f',
  'macos/Flutter/GeneratedPluginRegistrant.swift':
      '206fb2b93d98adb5ef381341ac739bdb99b56320dafab48356b7d0973ca44da6',
  'windows/flutter/generated_plugin_registrant.cc':
      'fb2c890edd86245b1edb0771758baf7ffd11aa9884cd56b2acd79fa927fe74b3',
};
