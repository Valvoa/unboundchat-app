// SPDX-License-Identifier: MIT
import '../../../core/config/backend_build_profile.dart';

/// Trusted inputs for one published connector release.
final class ByocReleasePins {
  ByocReleasePins({
    required this.connectorVersion,
    required this.connectorSha256,
    required this.hermesCommit,
  }) {
    final version = RegExp(
      r'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
      r'(?:-(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
      r'(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?'
      r'(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
    );
    if (version.stringMatch(connectorVersion) != connectorVersion ||
        RegExp(r'^[0-9a-f]{64}$').stringMatch(connectorSha256) !=
            connectorSha256 ||
        RegExp(r'^[0-9a-fA-F]{40}$').stringMatch(hermesCommit) !=
            hermesCommit) {
      throw const FormatException('Invalid BYOC release pins');
    }
  }

  static const _connectorVersion = '0.3.13';
  static const _connectorSha256 =
      '32ec99cd07a47aac62c953e8c8ce2ff1d5de9d04e192122601faddcd1d76f84e';
  static const _hermesCommit = 'd923a5eb487a17c0a68801bba9ef0f56c81040a8';

  /// Local BYOK builds never offer a hosted connector installation.
  static ByocReleasePins? get current {
    final baseUrl = BackendBuildProfile.selected.connectorReleaseBaseUrl;
    if (baseUrl.isEmpty) return null;
    return ByocReleasePins(
      connectorVersion: _connectorVersion,
      connectorSha256: _connectorSha256,
      hermesCommit: _hermesCommit,
    );
  }

  final String connectorVersion;
  final String connectorSha256;
  final String hermesCommit;
}
