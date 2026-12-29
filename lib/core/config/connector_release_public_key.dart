// SPDX-License-Identifier: MIT
/// Public Ed25519 trust anchor shared by cloud-init and release staging.
/// Rotate only with a reviewed installer and existing-install migration.
const connectorReleasePublicKeyPem = '''-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAySYEDpV/GjqtLiZpnQSXmJ4/HnXR4WiWCuCExyN42sU=
-----END PUBLIC KEY-----
''';
