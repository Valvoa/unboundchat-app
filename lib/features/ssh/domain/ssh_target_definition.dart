// SPDX-License-Identifier: MIT
/// A saved SSH destination. Model calls use [id], never a host supplied by the
/// model. Credential bytes are stored separately and never enter this object.
final class SshTargetDefinition {
  const SshTargetDefinition({
    required this.id,
    required this.label,
    required this.host,
    required this.port,
    required this.username,
    required this.authentication,
    required this.hostKeyType,
    required this.hostKeyFingerprint,
  });

  final String id;
  final String label;
  final String host;
  final int port;
  final String username;
  final String authentication;
  final String hostKeyType;
  final String hostKeyFingerprint;

  Map<String, Object> toJson() => {
    'id': id,
    'label': label,
    'host': host,
    'port': port,
    'username': username,
    'authentication': authentication,
    'hostKeyType': hostKeyType,
    'hostKeyFingerprint': hostKeyFingerprint,
  };

  static SshTargetDefinition fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid SSH target');
    final id = value['id'];
    final label = value['label'];
    final host = value['host'];
    final port = value['port'];
    final username = value['username'];
    final authentication = value['authentication'];
    final keyType = value['hostKeyType'];
    final fingerprint = value['hostKeyFingerprint'];
    if (id is! String ||
        !RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(id) ||
        label is! String ||
        label.trim().isEmpty ||
        label.length > 100 ||
        host is! String ||
        host.trim().isEmpty ||
        host.length > 253 ||
        host.contains(RegExp(r'[/\\\s@]')) ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        username is! String ||
        username.trim().isEmpty ||
        username.length > 128 ||
        !const {'key', 'password'}.contains(authentication) ||
        keyType is! String ||
        keyType.trim().isEmpty ||
        keyType.length > 64 ||
        fingerprint is! String ||
        !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(fingerprint)) {
      throw const FormatException('Invalid SSH target');
    }
    return SshTargetDefinition(
      id: id,
      label: label.trim(),
      host: host.trim(),
      port: port,
      username: username.trim(),
      authentication: authentication as String,
      hostKeyType: keyType,
      hostKeyFingerprint: fingerprint,
    );
  }
}

/// A per-conversation authorization. For synced accounts the conversation is
/// identified by its stable sync id, not its device-local database row id.
final class SshTargetGrant {
  const SshTargetGrant({
    required this.id,
    required this.conversationSyncId,
    required this.targetId,
  });

  final String id;
  final String conversationSyncId;
  final String targetId;

  Map<String, String> toJson() => {
    'id': id,
    'conversationSyncId': conversationSyncId,
    'targetId': targetId,
  };

  static SshTargetGrant fromJson(Object? value) {
    if (value is! Map ||
        value['id'] is! String ||
        value['conversationSyncId'] is! String ||
        value['targetId'] is! String) {
      throw const FormatException('Invalid SSH grant');
    }
    return SshTargetGrant(
      id: value['id'] as String,
      conversationSyncId: value['conversationSyncId'] as String,
      targetId: value['targetId'] as String,
    );
  }
}
