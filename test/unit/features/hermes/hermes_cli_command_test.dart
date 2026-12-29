// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_cli_command.dart';

void main() {
  test('appends relay to secure and loopback roots', () {
    const cases = {
      'https://relay.example.test': 'wss://relay.example.test/relay',
      'https://relay.example.test/': 'wss://relay.example.test/relay',
      'https://relay.example.test:9443': 'wss://relay.example.test:9443/relay',
      'http://localhost:8787': 'ws://localhost:8787/relay',
      'http://127.0.0.1:8787': 'ws://127.0.0.1:8787/relay',
      'http://[::1]:8787': 'ws://[::1]:8787/relay',
    };

    for (final MapEntry(key: configured, value: expected) in cases.entries) {
      final commands = buildHermesCliCommands(
        enrollmentCode: 'opaque-code',
        relayBaseUri: Uri.parse(configured),
      );

      expect(
        commands.enrollment,
        startsWith(
          "hermes config set --force gateway.idp.token_url '${expected.replaceFirst('wss:', 'https:').replaceFirst('ws:', 'http:')}/idp'; ",
        ),
      );
      expect(
        commands.enrollment,
        endsWith("--connector-url '$expected'"),
        reason: configured,
      );
    }
  });

  test('builds stock commands and keeps authority port and base path', () {
    final commands = buildHermesCliCommands(
      enrollmentCode: r'opaque-$;&|*?[]{}! code',
      relayBaseUri: Uri.parse('https://relay.example.test:9443/base/'),
    );

    expect(
      commands.configCommand,
      "hermes config set --force gateway.idp.token_url 'https://relay.example.test:9443/base/relay/idp'",
    );
    expect(
      commands.enrollCommand,
      "hermes gateway enroll --token 'opaque-\$;&|*?[]{}! code' "
      "--connector-url 'wss://relay.example.test:9443/base/relay'",
    );
    expect(
      commands.enrollment,
      "hermes config set --force gateway.idp.token_url 'https://relay.example.test:9443/base/relay/idp'; "
      "hermes gateway enroll --token 'opaque-\$;&|*?[]{}! code' "
      "--connector-url 'wss://relay.example.test:9443/base/relay'",
    );
  });

  test('returns restart as a separate stock command', () {
    final commands = buildHermesCliCommands(
      enrollmentCode: 'opaque-code',
      relayBaseUri: Uri.parse('https://relay.example.test'),
    );

    expect(commands.restart, 'hermes gateway restart');
    expect(commands.enrollment, isNot(contains(commands.restart)));
  });

  test('appends the endpoint after a base prefix ending in relay', () {
    final commands = buildHermesCliCommands(
      enrollmentCode: 'opaque-code',
      relayBaseUri: Uri.parse('https://relay.example.test/base/relay/'),
    );

    expect(
      commands.enrollment,
      endsWith("--connector-url 'wss://relay.example.test/base/relay/relay'"),
    );
  });

  test('preserves empty segments inside the configured base path', () {
    final commands = buildHermesCliCommands(
      enrollmentCode: 'opaque-code',
      relayBaseUri: Uri.parse('https://relay.example.test/base//proxy/'),
    );

    expect(
      commands.enrollment,
      endsWith("--connector-url 'wss://relay.example.test/base//proxy/relay'"),
    );
  });

  test('allows local HTTP only and converts it to WS', () {
    for (final uri in [
      Uri.parse('http://localhost:8787/root'),
      Uri.parse('http://127.0.0.1:8787/root'),
      Uri.parse('http://[::1]:8787/root'),
    ]) {
      expect(
        buildHermesCliCommands(
          enrollmentCode: 'opaque-code',
          relayBaseUri: uri,
        ).enrollment,
        contains("--connector-url 'ws://"),
      );
    }
    expect(
      () => buildHermesCliCommands(
        enrollmentCode: 'opaque-code',
        relayBaseUri: Uri.parse('http://relay.example.test/root'),
      ),
      throwsArgumentError,
    );
  });

  test('rejects user info query fragment quotes and controls', () {
    final unsafeUris = [
      Uri.parse('https://user@relay.example.test/base'),
      Uri.parse('https://relay.example.test/base?token=value'),
      Uri.parse('https://relay.example.test/base#fragment'),
      Uri.parse('https://relay.example.test/base%22quote'),
      Uri.parse('https://relay.example.test/base%0Aline'),
    ];
    for (final uri in unsafeUris) {
      expect(
        () => buildHermesCliCommands(
          enrollmentCode: 'opaque-code',
          relayBaseUri: uri,
        ),
        throwsArgumentError,
      );
    }
    for (final code in ["opaque'code", 'opaque"code', 'opaque\ncode']) {
      expect(
        () => buildHermesCliCommands(
          enrollmentCode: code,
          relayBaseUri: Uri.parse('https://relay.example.test'),
        ),
        throwsArgumentError,
      );
    }
  });

  test('rejects every PowerShell quote character', () {
    const quotes = [
      "'",
      '"',
      '\u2018',
      '\u2019',
      '\u201A',
      '\u201B',
      '\u201C',
      '\u201D',
      '\u201E',
    ];

    for (final quote in quotes) {
      expect(
        () => buildHermesCliCommands(
          enrollmentCode: 'opaque${quote}code',
          relayBaseUri: Uri.parse('https://relay.example.test'),
        ),
        throwsArgumentError,
        reason: 'enrollment code U+${quote.codeUnitAt(0).toRadixString(16)}',
      );
      expect(
        () => buildHermesCliCommands(
          enrollmentCode: 'opaque-code',
          relayBaseUri: Uri.https('relay.example.test', '/base${quote}segment'),
        ),
        throwsArgumentError,
        reason: 'relay URI U+${quote.codeUnitAt(0).toRadixString(16)}',
      );
    }
  });

  test('redacts every rejected enrollment quote from ArgumentError', () {
    const quoteCodeUnits = [
      0x27,
      0x22,
      0x2018,
      0x2019,
      0x201A,
      0x201B,
      0x201C,
      0x201D,
      0x201E,
    ];

    for (final codeUnit in quoteCodeUnits) {
      final marker = _syntheticSecretMarker('enrollment-quote', codeUnit);
      _expectRedactedArgumentError(
        () => buildHermesCliCommands(
          enrollmentCode: marker,
          relayBaseUri: Uri.parse('https://relay.example.test'),
        ),
        caseName: 'enrollment quote U+${_hexCodeUnit(codeUnit)}',
        expectedName: 'enrollmentCode',
        expectedMessage: 'unsafe shell argument',
        secretMarkers: [marker],
      );
    }
  });

  test('redacts every rejected enrollment control from ArgumentError', () {
    final controlCodeUnits = [
      for (var codeUnit = 0; codeUnit < 0x20; codeUnit++) codeUnit,
      0x7F,
    ];

    for (final codeUnit in controlCodeUnits) {
      final marker = _syntheticSecretMarker('enrollment-control', codeUnit);
      _expectRedactedArgumentError(
        () => buildHermesCliCommands(
          enrollmentCode: marker,
          relayBaseUri: Uri.parse('https://relay.example.test'),
        ),
        caseName: 'enrollment control U+${_hexCodeUnit(codeUnit)}',
        expectedName: 'enrollmentCode',
        expectedMessage: 'unsafe shell argument',
        secretMarkers: [marker],
      );
    }
  });

  test('redacts rejected relay URI details from ArgumentError', () {
    const userInfoMarker = 'synthetic-user-info-private';
    const queryMarker = 'synthetic-query-private';
    const fragmentMarker = 'synthetic-fragment-private';
    const schemeMarker = 'synthetic-scheme-private';
    const remoteHttpMarker = 'synthetic-remote-http-private';
    final rawPathMarker = _syntheticSecretMarker('raw-path', 0x27);
    final decodedPathMarker = _syntheticSecretMarker('decoded-path', 0x22);

    final cases = [
      (
        name: 'user info',
        uri: Uri.parse('https://$userInfoMarker@relay.example.test/base'),
        message: 'invalid relay URI',
        markers: [userInfoMarker],
      ),
      (
        name: 'query',
        uri: Uri.parse('https://relay.example.test/base?value=$queryMarker'),
        message: 'invalid relay URI',
        markers: [queryMarker],
      ),
      (
        name: 'fragment',
        uri: Uri.parse('https://relay.example.test/base#$fragmentMarker'),
        message: 'invalid relay URI',
        markers: [fragmentMarker],
      ),
      (
        name: 'unsupported scheme',
        uri: Uri.parse('ftp://relay.example.test/$schemeMarker'),
        message: 'relay URI must use HTTPS or loopback HTTP',
        markers: [schemeMarker],
      ),
      (
        name: 'remote HTTP',
        uri: Uri.parse('http://relay.example.test/$remoteHttpMarker'),
        message: 'relay URI must use HTTPS or loopback HTTP',
        markers: [remoteHttpMarker],
      ),
      (
        name: 'unsafe raw path character',
        uri: Uri.parse('https://relay.example.test/$rawPathMarker'),
        message: 'unsafe shell argument',
        markers: [rawPathMarker],
      ),
      (
        name: 'unsafe decoded path character',
        uri: Uri.parse(
          'https://relay.example.test/'
          '${Uri.encodeComponent(decodedPathMarker)}',
        ),
        message: 'unsafe shell argument',
        markers: [decodedPathMarker],
      ),
    ];

    for (final testCase in cases) {
      _expectRedactedArgumentError(
        () => buildHermesCliCommands(
          enrollmentCode: 'opaque-code',
          relayBaseUri: testCase.uri,
        ),
        caseName: 'relay URI ${testCase.name}',
        expectedName: 'relayBaseUri',
        expectedMessage: testCase.message,
        secretMarkers: testCase.markers,
      );
    }
  });
}

String _syntheticSecretMarker(String kind, int codeUnit) {
  return 'synthetic-$kind-${_hexCodeUnit(codeUnit)}-'
      '${String.fromCharCode(codeUnit)}-private';
}

String _hexCodeUnit(int codeUnit) {
  return codeUnit.toRadixString(16).padLeft(4, '0').toUpperCase();
}

void _expectRedactedArgumentError(
  void Function() action, {
  required String caseName,
  required String expectedName,
  required String expectedMessage,
  required List<String> secretMarkers,
}) {
  ArgumentError? captured;
  expect(
    action,
    throwsA(
      isA<ArgumentError>().having(
        (error) {
          captured = error;
          return true;
        },
        'captured ArgumentError',
        isTrue,
      ),
    ),
    reason: '$caseName must keep the ArgumentError contract',
  );

  final error = captured!;
  final exposedText = <String, String>{
    'toString': error.toString(),
    'invalidValue': error.invalidValue?.toString() ?? '',
    'message': error.message?.toString() ?? '',
    'name': error.name ?? '',
    if (error.invalidValue case final Uri uri) 'invalidValue.path': uri.path,
  };
  for (final marker in secretMarkers) {
    for (final field in exposedText.entries) {
      expect(
        field.value,
        isNot(contains(marker)),
        reason: '$caseName must redact the marker from ${field.key}',
      );
    }
  }
  expect(
    error.invalidValue,
    isNull,
    reason: '$caseName must not retain the rejected value',
  );
  expect(error.message, expectedMessage, reason: caseName);
  expect(error.name, expectedName, reason: caseName);
}
