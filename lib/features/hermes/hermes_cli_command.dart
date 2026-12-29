// SPDX-License-Identifier: MIT
/// Restarts Hermes from a terminal on its computer.
const hermesRestartCommand = 'hermes gateway restart';

/// Copyable stock Hermes commands for enrollment and restart.
final class HermesCliCommands {
  const HermesCliCommands({
    required this.configCommand,
    required this.enrollCommand,
    required this.restart,
  });

  final String configCommand;
  final String enrollCommand;
  final String restart;

  /// Both setup commands on one line.
  String get enrollment => '$configCommand; $enrollCommand';
}

/// Builds shell-safe commands without reading credentials or invoking a shell.
HermesCliCommands buildHermesCliCommands({
  required String enrollmentCode,
  required Uri relayBaseUri,
}) {
  _requireSafeArgument(enrollmentCode, name: 'enrollmentCode');
  final connectorUri = _connectorUri(relayBaseUri);
  final connectorUrl = connectorUri.toString();
  _requireSafeArgument(connectorUrl, name: 'connectorUrl');
  final idpUrl = connectorUri
      .replace(scheme: relayBaseUri.scheme, path: '${connectorUri.path}/idp')
      .toString();
  _requireSafeArgument(idpUrl, name: 'idpUrl');
  return HermesCliCommands(
    // The identity endpoint goes into Hermes' own config rather than an
    // environment prefix: `; ` and single quotes work in both POSIX shells and
    // PowerShell, and the saved URL also serves Hermes' later self-provision.
    configCommand: "hermes config set --force gateway.idp.token_url '$idpUrl'",
    enrollCommand:
        "hermes gateway enroll --token '$enrollmentCode' "
        "--connector-url '$connectorUrl'",
    restart: hermesRestartCommand,
  );
}

Uri _connectorUri(Uri baseUri) {
  if (baseUri.host.isEmpty ||
      baseUri.userInfo.isNotEmpty ||
      baseUri.hasQuery ||
      baseUri.hasFragment) {
    throw ArgumentError('invalid relay URI', 'relayBaseUri');
  }
  final scheme = switch (baseUri.scheme) {
    'https' => 'wss',
    'http' when _isLoopbackHost(baseUri.host) => 'ws',
    _ => throw ArgumentError(
      'relay URI must use HTTPS or loopback HTTP',
      'relayBaseUri',
    ),
  };
  if (baseUri.path.isNotEmpty) {
    _requireSafeArgument(baseUri.path, name: 'relayBaseUri');
  }
  final pathSegments = baseUri.pathSegments.toList(growable: true);
  while (pathSegments.isNotEmpty && pathSegments.last.isEmpty) {
    pathSegments.removeLast();
  }
  for (final segment in pathSegments) {
    if (segment.isNotEmpty) {
      _requireSafeArgument(segment, name: 'relayBaseUri');
    }
  }
  pathSegments.add('relay');
  return baseUri.replace(
    scheme: scheme,
    pathSegments: pathSegments,
    query: null,
    fragment: null,
    userInfo: '',
  );
}

bool _isLoopbackHost(String host) {
  final normalized = host.toLowerCase();
  return normalized == 'localhost' ||
      normalized == '127.0.0.1' ||
      normalized == '::1';
}

void _requireSafeArgument(String value, {required String name}) {
  if (value.isEmpty) {
    throw ArgumentError('unsafe shell argument', name);
  }
  for (final codeUnit in value.codeUnits) {
    if (codeUnit < 0x20 || codeUnit == 0x7f || _isPowerShellQuote(codeUnit)) {
      throw ArgumentError('unsafe shell argument', name);
    }
  }
}

bool _isPowerShellQuote(int codeUnit) => switch (codeUnit) {
  0x27 ||
  0x22 ||
  0x2018 ||
  0x2019 ||
  0x201a ||
  0x201b ||
  0x201c ||
  0x201d ||
  0x201e => true,
  _ => false,
};
