// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

class FakeConnectorProviderId {
  const FakeConnectorProviderId._({
    required this.value,
    required this.providerType,
  });

  static const gmail = FakeConnectorProviderId._(
    value: 'gmail',
    providerType: ConnectorProviderType.gmail,
  );
  static const drive = FakeConnectorProviderId._(
    value: 'drive',
    providerType: ConnectorProviderType.googleDrive,
  );
  static const calendar = FakeConnectorProviderId._(
    value: 'calendar',
    providerType: ConnectorProviderType.googleCalendar,
  );
  static const contacts = FakeConnectorProviderId._(
    value: 'contacts',
    providerType: ConnectorProviderType.googleContacts,
  );

  static const values = [gmail, drive, calendar, contacts];

  final String value;
  final ConnectorProviderType providerType;

  bool get hasProductionProviderType =>
      providerType != ConnectorProviderType.unknown;

  static FakeConnectorProviderId? tryParse(String value) {
    final normalized = value.trim().toLowerCase();
    for (final provider in values) {
      if (provider.value == normalized) return provider;
    }
    return null;
  }

  @override
  bool operator ==(Object other) {
    return other is FakeConnectorProviderId && other.value == value;
  }

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => value;
}

class FakeConnectorAccountFixture {
  const FakeConnectorAccountFixture({
    required this.accountId,
    required this.providerId,
    required this.displayName,
    required this.grantedScopes,
    required this.authenticatedAt,
    this.permissionCategory = AgentPermissionCategory.connectorMetadataRead,
  });

  final String accountId;
  final FakeConnectorProviderId providerId;
  final String displayName;
  final List<String> grantedScopes;
  final DateTime authenticatedAt;
  final AgentPermissionCategory permissionCategory;
}

class FakeConnectorItemFixture {
  const FakeConnectorItemFixture({
    required this.ordinal,
    required this.itemId,
    required this.accountId,
    required this.providerId,
    required this.kind,
    required this.title,
    required this.snippet,
    required this.providerCreatedAt,
    required this.providerUpdatedAt,
    required this.metadata,
    required this.fullContent,
    this.mimeType,
    this.metadataPermission = AgentPermissionCategory.connectorMetadataRead,
    this.contentPermission = AgentPermissionCategory.connectorContentRead,
  });

  final int ordinal;
  final String itemId;
  final String accountId;
  final FakeConnectorProviderId providerId;
  final ConnectorItemKind kind;
  final String title;
  final String snippet;
  final String? mimeType;
  final DateTime providerCreatedAt;
  final DateTime providerUpdatedAt;
  final Map<String, String> metadata;
  final String fullContent;
  final AgentPermissionCategory metadataPermission;
  final AgentPermissionCategory contentPermission;

  Iterable<String> get searchableMetadataFields sync* {
    yield title;
    yield snippet;
    for (final entry in metadata.entries) {
      yield entry.key;
      yield entry.value;
    }
  }
}

class FakeConnectorFixtures {
  FakeConnectorFixtures._();

  static final baseTime = DateTime.utc(2026, 6, 23, 10);

  static final accounts = List<FakeConnectorAccountFixture>.unmodifiable([
    FakeConnectorAccountFixture(
      accountId: 'fixture-gmail-account-alpha',
      providerId: FakeConnectorProviderId.gmail,
      displayName: 'Fixture Gmail Account Alpha',
      grantedScopes: const ['gmail.metadata.read', 'gmail.message.read'],
      authenticatedAt: baseTime,
    ),
    FakeConnectorAccountFixture(
      accountId: 'fixture-drive-account-alpha',
      providerId: FakeConnectorProviderId.drive,
      displayName: 'Fixture Drive Account Alpha',
      grantedScopes: const ['drive.metadata.read', 'drive.file.read'],
      authenticatedAt: baseTime.add(const Duration(minutes: 1)),
    ),
    FakeConnectorAccountFixture(
      accountId: 'fixture-calendar-account-alpha',
      providerId: FakeConnectorProviderId.calendar,
      displayName: 'Fixture Calendar Account Alpha',
      grantedScopes: const ['calendar.metadata.read', 'calendar.event.plan'],
      authenticatedAt: baseTime.add(const Duration(minutes: 2)),
    ),
    FakeConnectorAccountFixture(
      accountId: 'fixture-contacts-account-alpha',
      providerId: FakeConnectorProviderId.contacts,
      displayName: 'Fixture Contacts Account Alpha',
      grantedScopes: const ['contacts.metadata.read'],
      authenticatedAt: baseTime.add(const Duration(minutes: 3)),
    ),
  ]);

  static final items = List<FakeConnectorItemFixture>.unmodifiable([
    FakeConnectorItemFixture(
      ordinal: 1,
      itemId: 'fixture-gmail-message-alpha',
      accountId: 'fixture-gmail-account-alpha',
      providerId: FakeConnectorProviderId.gmail,
      kind: ConnectorItemKind.message,
      title: 'Fixture Gmail Message Alpha',
      snippet: 'Synthetic inbox summary for connector planning.',
      mimeType: 'message/rfc822',
      providerCreatedAt: baseTime.add(const Duration(minutes: 10)),
      providerUpdatedAt: baseTime.add(const Duration(minutes: 11)),
      metadata: const {
        'senderLabel': 'Fixture Sender Alpha',
        'mailboxLabel': 'fixture-inbox',
        'topicLabel': 'planning',
      },
      fullContent:
          'Fake connector content for fixture-gmail-message-alpha. '
          'Synthetic message body for tests only. '
          'Planning notes are placeholders.',
    ),
    FakeConnectorItemFixture(
      ordinal: 2,
      itemId: 'fixture-gmail-message-beta',
      accountId: 'fixture-gmail-account-alpha',
      providerId: FakeConnectorProviderId.gmail,
      kind: ConnectorItemKind.message,
      title: 'Fixture Gmail Message Beta',
      snippet: 'Synthetic inbox summary for review routing.',
      mimeType: 'message/rfc822',
      providerCreatedAt: baseTime.add(const Duration(minutes: 12)),
      providerUpdatedAt: baseTime.add(const Duration(minutes: 13)),
      metadata: const {
        'senderLabel': 'Fixture Sender Beta',
        'mailboxLabel': 'fixture-work',
        'topicLabel': 'review',
      },
      fullContent:
          'Fake connector content for fixture-gmail-message-beta. '
          'Synthetic message body for tests only. '
          'Review routing notes are placeholders.',
    ),
    FakeConnectorItemFixture(
      ordinal: 3,
      itemId: 'fixture-drive-file-alpha',
      accountId: 'fixture-drive-account-alpha',
      providerId: FakeConnectorProviderId.drive,
      kind: ConnectorItemKind.file,
      title: 'Fixture Drive File Alpha',
      snippet: 'Synthetic drive file summary for planning notes.',
      mimeType: 'text/plain',
      providerCreatedAt: baseTime.add(const Duration(minutes: 20)),
      providerUpdatedAt: baseTime.add(const Duration(minutes: 21)),
      metadata: const {
        'folderLabel': 'Fixture Folder Alpha',
        'fileState': 'draft',
        'topicLabel': 'planning',
      },
      fullContent:
          'Fake connector content for fixture-drive-file-alpha. '
          'Synthetic drive file body for tests only. '
          'All paragraphs are bounded placeholders.',
    ),
    FakeConnectorItemFixture(
      ordinal: 4,
      itemId: 'fixture-drive-folder-alpha',
      accountId: 'fixture-drive-account-alpha',
      providerId: FakeConnectorProviderId.drive,
      kind: ConnectorItemKind.folder,
      title: 'Fixture Drive Folder Alpha',
      snippet: 'Synthetic drive folder summary for grouped files.',
      mimeType: 'application/vnd.google-apps.folder',
      providerCreatedAt: baseTime.add(const Duration(minutes: 22)),
      providerUpdatedAt: baseTime.add(const Duration(minutes: 23)),
      metadata: const {
        'folderLabel': 'Fixture Folder Alpha',
        'folderState': 'active',
        'topicLabel': 'grouping',
      },
      fullContent:
          'Fake connector content for fixture-drive-folder-alpha. '
          'Synthetic folder listing for tests only. '
          'Folder entries are placeholder labels.',
    ),
    FakeConnectorItemFixture(
      ordinal: 5,
      itemId: 'fixture-calendar-event-alpha',
      accountId: 'fixture-calendar-account-alpha',
      providerId: FakeConnectorProviderId.calendar,
      kind: ConnectorItemKind.event,
      title: 'Synthetic Calendar Planning Block',
      snippet: 'Synthetic calendar event summary for a planning block.',
      providerCreatedAt: baseTime.add(const Duration(minutes: 30)),
      providerUpdatedAt: baseTime.add(const Duration(minutes: 31)),
      metadata: const {
        'calendarLabel': 'Fixture Calendar Alpha',
        'eventState': 'tentative',
        'topicLabel': 'planning',
      },
      fullContent:
          'Fake connector content for fixture-calendar-event-alpha. '
          'Synthetic calendar details for tests only. '
          'Agenda entries are placeholder labels.',
    ),
    FakeConnectorItemFixture(
      ordinal: 6,
      itemId: 'fixture-contacts-entry-alpha',
      accountId: 'fixture-contacts-account-alpha',
      providerId: FakeConnectorProviderId.contacts,
      kind: ConnectorItemKind.contact,
      title: 'Demo Contact One',
      snippet: 'Synthetic contact metadata summary for connector tests.',
      providerCreatedAt: baseTime.add(const Duration(minutes: 40)),
      providerUpdatedAt: baseTime.add(const Duration(minutes: 41)),
      metadata: const {
        'contactGroup': 'fixture-group-alpha',
        'noteLabel': 'demo-contact',
        'topicLabel': 'reference',
      },
      fullContent:
          'Fake connector content for fixture-contacts-entry-alpha. '
          'Synthetic contact notes for tests only. '
          'No personal fields are present.',
    ),
  ]);

  static FakeConnectorAccountFixture accountById(String accountId) {
    for (final account in accounts) {
      if (account.accountId == accountId) return account;
    }
    throw ArgumentError('Unknown fake connector account');
  }

  static FakeConnectorAccountFixture accountForProvider(
    FakeConnectorProviderId providerId, {
    String? accountId,
  }) {
    for (final account in accounts) {
      if (account.providerId != providerId) continue;
      if (accountId != null && account.accountId != accountId) continue;
      return account;
    }
    throw ArgumentError('Unknown fake connector account');
  }

  static FakeConnectorItemFixture itemById({
    required FakeConnectorProviderId providerId,
    required String itemId,
    String? accountId,
  }) {
    for (final item in items) {
      if (item.providerId != providerId) continue;
      if (item.itemId != itemId) continue;
      if (accountId != null && item.accountId != accountId) continue;
      return item;
    }
    throw ArgumentError('Unknown fake connector item');
  }

  static List<FakeConnectorItemFixture> itemsForProvider({
    required FakeConnectorProviderId providerId,
    String? accountId,
    ConnectorItemKind? kind,
  }) {
    return items
        .where((item) {
          if (item.providerId != providerId) return false;
          if (accountId != null && item.accountId != accountId) return false;
          if (kind != null && item.kind != kind) return false;
          return true;
        })
        .toList(growable: false);
  }

  static Iterable<String> privacyAuditStrings() sync* {
    for (final account in accounts) {
      yield account.accountId;
      yield account.providerId.value;
      yield account.displayName;
      yield* account.grantedScopes;
    }
    for (final item in items) {
      yield item.itemId;
      yield item.accountId;
      yield item.providerId.value;
      yield item.kind.storageValue;
      yield item.title;
      yield item.snippet;
      if (item.mimeType != null) yield item.mimeType!;
      yield item.fullContent;
      for (final entry in item.metadata.entries) {
        yield entry.key;
        yield entry.value;
      }
    }
  }
}
