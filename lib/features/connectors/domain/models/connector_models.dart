// SPDX-License-Identifier: MIT
import 'dart:convert';

enum ConnectorProviderType {
  gmail,
  googleDrive,
  googleCalendar,
  googleContacts,
  unknown;

  static ConnectorProviderType fromStorageValue(String value) {
    switch (value.trim().toLowerCase()) {
      case 'gmail':
        return ConnectorProviderType.gmail;
      case 'drive':
      case 'google_drive':
      case 'google-drive':
        return ConnectorProviderType.googleDrive;
      case 'calendar':
      case 'google_calendar':
      case 'google-calendar':
        return ConnectorProviderType.googleCalendar;
      case 'contacts':
      case 'google_contacts':
      case 'google-contacts':
      case 'people':
      case 'google_people':
      case 'google-people':
        return ConnectorProviderType.googleContacts;
      default:
        return ConnectorProviderType.unknown;
    }
  }

  String get storageValue {
    return switch (this) {
      ConnectorProviderType.gmail => 'gmail',
      ConnectorProviderType.googleDrive => 'drive',
      ConnectorProviderType.googleCalendar => 'calendar',
      ConnectorProviderType.googleContacts => 'contacts',
      ConnectorProviderType.unknown => 'unknown',
    };
  }

  List<String> get storageValues {
    return switch (this) {
      ConnectorProviderType.gmail => const ['gmail'],
      ConnectorProviderType.googleDrive => const [
        'drive',
        'google_drive',
        'google-drive',
      ],
      ConnectorProviderType.googleCalendar => const [
        'calendar',
        'google_calendar',
        'google-calendar',
      ],
      ConnectorProviderType.googleContacts => const [
        'contacts',
        'google_contacts',
        'google-contacts',
        'people',
        'google_people',
        'google-people',
      ],
      ConnectorProviderType.unknown => const ['unknown'],
    };
  }
}

enum ConnectorAccountStatus {
  connected,
  authRequired,
  authExpired,
  error,
  disconnecting,
  unknown;

  static ConnectorAccountStatus fromStorageValue(String value) {
    switch (value.trim().toLowerCase()) {
      case 'connected':
        return ConnectorAccountStatus.connected;
      case 'auth_required':
        return ConnectorAccountStatus.authRequired;
      case 'auth_expired':
        return ConnectorAccountStatus.authExpired;
      case 'error':
        return ConnectorAccountStatus.error;
      case 'disconnecting':
        return ConnectorAccountStatus.disconnecting;
      default:
        return ConnectorAccountStatus.unknown;
    }
  }

  String get storageValue {
    return switch (this) {
      ConnectorAccountStatus.connected => 'connected',
      ConnectorAccountStatus.authRequired => 'auth_required',
      ConnectorAccountStatus.authExpired => 'auth_expired',
      ConnectorAccountStatus.error => 'error',
      ConnectorAccountStatus.disconnecting => 'disconnecting',
      ConnectorAccountStatus.unknown => 'unknown',
    };
  }
}

enum ConnectorItemKind {
  message,
  thread,
  document,
  file,
  folder,
  event,
  contact,
  unknown;

  static ConnectorItemKind fromStorageValue(String value) {
    switch (value.trim().toLowerCase()) {
      case 'message':
      case 'email':
        return ConnectorItemKind.message;
      case 'thread':
      case 'email_thread':
      case 'email-thread':
      case 'gmail_thread':
      case 'gmail-thread':
        return ConnectorItemKind.thread;
      case 'document':
        return ConnectorItemKind.document;
      case 'file':
      case 'drive_file':
      case 'drive-file':
        return ConnectorItemKind.file;
      case 'folder':
      case 'drive_folder':
      case 'drive-folder':
        return ConnectorItemKind.folder;
      case 'event':
      case 'calendar_event':
      case 'calendar-event':
        return ConnectorItemKind.event;
      case 'contact':
      case 'person':
      case 'people_contact':
      case 'people-contact':
        return ConnectorItemKind.contact;
      default:
        return ConnectorItemKind.unknown;
    }
  }

  String get storageValue {
    return switch (this) {
      ConnectorItemKind.message => 'message',
      ConnectorItemKind.thread => 'thread',
      ConnectorItemKind.document => 'document',
      ConnectorItemKind.file => 'file',
      ConnectorItemKind.folder => 'folder',
      ConnectorItemKind.event => 'event',
      ConnectorItemKind.contact => 'contact',
      ConnectorItemKind.unknown => 'unknown',
    };
  }

  List<String> get storageValues {
    return switch (this) {
      ConnectorItemKind.message => const ['message', 'email'],
      ConnectorItemKind.thread => const [
        'thread',
        'email_thread',
        'email-thread',
        'gmail_thread',
        'gmail-thread',
      ],
      ConnectorItemKind.document => const ['document'],
      ConnectorItemKind.file => const ['file', 'drive_file', 'drive-file'],
      ConnectorItemKind.folder => const [
        'folder',
        'drive_folder',
        'drive-folder',
      ],
      ConnectorItemKind.event => const [
        'event',
        'calendar_event',
        'calendar-event',
      ],
      ConnectorItemKind.contact => const [
        'contact',
        'person',
        'people_contact',
        'people-contact',
      ],
      ConnectorItemKind.unknown => const ['unknown'],
    };
  }
}

enum ConnectorSyncStatus {
  idle,
  syncing,
  error,
  disabled,
  unknown;

  static ConnectorSyncStatus fromStorageValue(String value) {
    switch (value.trim().toLowerCase()) {
      case 'idle':
        return ConnectorSyncStatus.idle;
      case 'syncing':
        return ConnectorSyncStatus.syncing;
      case 'error':
        return ConnectorSyncStatus.error;
      case 'disabled':
        return ConnectorSyncStatus.disabled;
      default:
        return ConnectorSyncStatus.unknown;
    }
  }

  String get storageValue {
    return switch (this) {
      ConnectorSyncStatus.idle => 'idle',
      ConnectorSyncStatus.syncing => 'syncing',
      ConnectorSyncStatus.error => 'error',
      ConnectorSyncStatus.disabled => 'disabled',
      ConnectorSyncStatus.unknown => 'unknown',
    };
  }
}

class ConnectorSnippet {
  factory ConnectorSnippet(String text) {
    final normalized = _normalizeSafeText(text);
    if (normalized == null) {
      throw ArgumentError('snippet is empty');
    }
    _validateSnippet(normalized);
    return ConnectorSnippet._(normalized);
  }

  const ConnectorSnippet._(this.text);

  static const maxChars = 500;
  static const maxBytes = 2048;

  final String text;

  static ConnectorSnippet? tryCreate(String? text) {
    final normalized = _normalizeSafeText(text);
    if (normalized == null) return null;
    try {
      _validateSnippet(normalized);
      return ConnectorSnippet._(normalized);
    } on ArgumentError {
      return null;
    }
  }
}

class ConnectorSnippetMetadataKeys {
  ConnectorSnippetMetadataKeys._();

  static const source = 'snippetSource';
  static const refreshedAt = 'snippetRefreshedAt';
  static const providerUpdatedAt = 'snippetProviderUpdatedAt';
}

class ConnectorSnippetSources {
  ConnectorSnippetSources._();

  static const driveDescription = 'drive_description';
  static const providerMetadata = 'provider_metadata';
  static const unknown = 'unknown';

  static const allowed = {driveDescription, providerMetadata};
}

class ConnectorAccountSummary {
  const ConnectorAccountSummary({
    required this.id,
    required this.accountUuid,
    required this.provider,
    required this.status,
    required this.grantedScopes,
    required this.createdAt,
    required this.updatedAt,
    this.displayEmail,
    this.displayName,
    this.lastErrorType,
    this.lastAuthAt,
    this.disconnectedAt,
  });

  final int id;
  final String accountUuid;
  final ConnectorProviderType provider;
  final ConnectorAccountStatus status;
  final List<String> grantedScopes;
  final String? displayEmail;
  final String? displayName;
  final String? lastErrorType;
  final DateTime? lastAuthAt;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? disconnectedAt;
}

class ConnectorItemSummary {
  const ConnectorItemSummary({
    required this.id,
    required this.itemUuid,
    required this.accountId,
    required this.provider,
    required this.kind,
    required this.firstSeenAt,
    required this.lastSeenAt,
    required this.isDeleted,
    this.title,
    this.mimeType,
    this.providerCreatedAt,
    this.providerUpdatedAt,
    this.snippet,
    this.snippetSource,
    this.snippetRefreshedAt,
    this.snippetProviderUpdatedAt,
    this.snippetStale = false,
    this.deletedAt,
  });

  final int id;
  final String itemUuid;
  final int accountId;
  final ConnectorProviderType provider;
  final ConnectorItemKind kind;
  final String? title;
  final String? mimeType;
  final DateTime? providerCreatedAt;
  final DateTime? providerUpdatedAt;
  final DateTime firstSeenAt;
  final DateTime lastSeenAt;
  final ConnectorSnippet? snippet;
  final String? snippetSource;
  final DateTime? snippetRefreshedAt;
  final DateTime? snippetProviderUpdatedAt;
  final bool snippetStale;
  final bool isDeleted;
  final DateTime? deletedAt;
}

/// Resolved folder location of a connector item, produced by walking the
/// locally cached parent-pointer chain as far up as the cache allows. Carries
/// only safe display names — never raw provider IDs.
///
/// [segments] holds the resolved ancestor folder names (closest-to-root
/// first) that could be named from the cache. [complete] is true only when the
/// walk terminated at an item with no parent pointer — i.e. every parent link
/// in the chain was resolvable; it is false when an ancestor link was missing
/// from the cache, meaning higher-level folders exist but are unknown.
///
/// IMPORTANT: this does NOT assert whether the top of the chain is the real
/// Drive "My Drive" root. The Drive metadata sync stores the root folder's id
/// as a parent but never caches the root folder itself, and it also ingests
/// shared/orphaned items that have no parent at all. Those two cases are
/// indistinguishable here, so a positive "in the drive root" claim is never
/// made. [resolved] is false when the item uuid matched nothing cached.
class ConnectorItemPath {
  const ConnectorItemPath({
    required this.segments,
    required this.complete,
    this.resolved = true,
  });

  /// Sentinel returned when an item uuid resolves to nothing cached.
  static const ConnectorItemPath unresolved = ConnectorItemPath(
    segments: <String>[],
    complete: false,
    resolved: false,
  );

  /// Ancestor folder display names, closest-to-root first, excluding the item.
  final List<String> segments;
  final bool complete;
  final bool resolved;

  /// Immediate parent folder display name, or null when unknown.
  String? get parentDisplayName => segments.isEmpty ? null : segments.last;
}

class ConnectorGmailMetadataSummary {
  const ConnectorGmailMetadataSummary({
    required this.accountId,
    required this.itemUuid,
    required this.kind,
    required this.labelIds,
    required this.labelCount,
    required this.firstSeenAt,
    required this.lastSeenAt,
    required this.isDeleted,
    this.threadItemUuid,
    this.subject,
    this.senderDisplaySummary,
    this.providerCreatedAt,
    this.providerUpdatedAt,
    this.snippet,
    this.snippetSource,
    this.snippetRefreshedAt,
    this.snippetProviderUpdatedAt,
    this.snippetStale = false,
    this.messageCount,
    this.deletedAt,
  });

  final int accountId;
  final String itemUuid;
  final ConnectorItemKind kind;
  final String? threadItemUuid;
  final String? subject;
  final String? senderDisplaySummary;
  final List<String> labelIds;
  final int labelCount;
  final int? messageCount;
  final DateTime? providerCreatedAt;
  final DateTime? providerUpdatedAt;
  final DateTime firstSeenAt;
  final DateTime lastSeenAt;
  final ConnectorSnippet? snippet;
  final String? snippetSource;
  final DateTime? snippetRefreshedAt;
  final DateTime? snippetProviderUpdatedAt;
  final bool snippetStale;
  final bool isDeleted;
  final DateTime? deletedAt;
}

class ConnectorSyncCursorSummary {
  const ConnectorSyncCursorSummary({
    required this.id,
    required this.accountId,
    required this.provider,
    required this.itemKind,
    required this.cursorKind,
    required this.status,
    required this.hasCursorToken,
    required this.createdAt,
    required this.updatedAt,
    this.cursorUpdatedAt,
    this.lastStartedAt,
    this.lastCompletedAt,
    this.errorType,
  });

  final int id;
  final int accountId;
  final ConnectorProviderType provider;
  final ConnectorItemKind itemKind;
  final String cursorKind;
  final ConnectorSyncStatus status;
  final bool hasCursorToken;
  final DateTime? cursorUpdatedAt;
  final DateTime? lastStartedAt;
  final DateTime? lastCompletedAt;
  final String? errorType;
  final DateTime createdAt;
  final DateTime updatedAt;
}

String? normalizeConnectorDisplayText(String? value, {required int maxChars}) {
  final normalized = _normalizeSafeText(value);
  if (normalized == null || normalized.length > maxChars) return null;
  if (_containsRawUrl(normalized) || _isBearerLikeSecret(normalized)) {
    return null;
  }
  return normalized;
}

String? normalizeConnectorScope(String? value, {int maxChars = 256}) {
  final normalized = _normalizeSafeText(value);
  if (normalized == null || normalized.length > maxChars) return null;
  if (_isBearerLikeSecret(normalized)) return null;
  if (_isGoogleOAuthScope(normalized)) return normalized;
  if (_containsRawUrl(normalized)) return null;
  return normalized;
}

List<String> decodeConnectorScopes(String encoded) {
  try {
    final decoded = jsonDecode(encoded);
    if (decoded is! List) return const [];
    return decoded
        .whereType<String>()
        .map(normalizeConnectorScope)
        .whereType<String>()
        .toList(growable: false);
  } on FormatException {
    return const [];
  }
}

void _validateSnippet(String value) {
  if (value.length > ConnectorSnippet.maxChars) {
    throw ArgumentError('snippet is too long');
  }
  if (utf8.encode(value).length > ConnectorSnippet.maxBytes) {
    throw ArgumentError('snippet exceeds byte limit');
  }
  if (_containsRawUrl(value) || _isBearerLikeSecret(value)) {
    throw ArgumentError('Unsafe snippet');
  }
}

String? _normalizeSafeText(String? value) {
  if (value == null) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x09) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    if (code == 0x20) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    buffer.writeCharCode(code);
    pendingSpace = false;
  }
  final normalized = buffer.toString().trim();
  return normalized.isEmpty ? null : normalized;
}

bool _containsRawUrl(String value) {
  return RegExp(r'https?://\S+', caseSensitive: false).hasMatch(value);
}

bool _isGoogleOAuthScope(String value) {
  return RegExp(
    r'^https://www\.googleapis\.com/auth/[A-Za-z0-9._/-]+$',
  ).hasMatch(value);
}

bool _isBearerLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (lower.contains('bearer ') ||
      lower.startsWith('ya29.') ||
      lower.contains('access_token') ||
      lower.contains('refresh_token') ||
      lower.contains('oauth_token')) {
    return true;
  }
  return RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  ).hasMatch(value);
}
