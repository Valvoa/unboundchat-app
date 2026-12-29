// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import '../../../../core/database/database.dart';
import '../../../../features/agent/domain/agent_calendar_availability.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_connector_auth_recovery.dart';
import '../../../../features/connectors/data/content/connector_content_fetch_models.dart';
import '../../../../features/connectors/data/content/connector_content_fetch_service.dart';
import '../../../../features/connectors/data/google/google_connector_calendar_read_client.dart';
import '../../../../features/connectors/data/repositories/connector_metadata_repository.dart';
import '../../../../features/connectors/data/sync/connector_metadata_sync_models.dart';
import '../../../../features/connectors/domain/models/connector_models.dart';
import '../../../../features/connectors/domain/repositories/connector_repository.dart'
    as connector_domain;
import 'workspace_capability.dart';

/// A validated connector account and item selected for Drive import.
class DriveImportTarget {
  const DriveImportTarget({required this.accountId, required this.itemUuid});

  final int accountId;
  final String itemUuid;
}

/// Fetched Drive import bytes with their content type and optional file name.
class DriveImportPayload {
  const DriveImportPayload({
    required this.bytes,
    required this.mimeType,
    required this.contentKind,
    this.fileName,
  });

  final List<int> bytes;
  final String? mimeType;
  final ConnectorFetchedContentKind contentKind;
  final String? fileName;
}

/// A fetched Drive import payload or the capability failure that prevented it.
class DriveImportFetchOutcome {
  const DriveImportFetchOutcome.payload(this.payload) : error = null;
  const DriveImportFetchOutcome.error(this.error) : payload = null;

  final DriveImportPayload? payload;
  final AgentCapabilityResult? error;
}

DriveImportTarget? driveImportTargetFromArguments(
  Map<String, dynamic> arguments,
) {
  final accountId = positiveIntArgument(arguments['account_id']);
  final itemUuid = safeConnectorItemUuid(arguments['item_uuid']);
  if (accountId == null || itemUuid == null) return null;
  return DriveImportTarget(accountId: accountId, itemUuid: itemUuid);
}

Future<DriveImportFetchOutcome> fetchDriveImportPayload({
  required AgentCapabilityCall call,
  required ConnectorContentFetchService contentFetchService,
  required DriveImportTarget target,
}) async {
  try {
    final result = await contentFetchService.fetchContent(
      ConnectorContentFetchRequest(
        accountId: target.accountId,
        itemUuid: target.itemUuid,
        // The kernel checked connector_content_read before dispatching
        // this capability; see AgentCapabilityKernel.execute.
        connectorContentReadGranted: true,
        mode: ConnectorContentFetchMode.importFile,
        maxBytes: _maxDriveImportBytes,
        maxChars: _maxDriveImportChars,
        isCancelled: call.isCancelled,
      ),
    );
    call.throwIfCancelled();
    if (result.provider != ConnectorProviderType.googleDrive) {
      return DriveImportFetchOutcome.error(
        driveImportFailure(
          'unsupported_provider',
          'Drive import only supports Google Drive items.',
        ),
      );
    }
    if (result.truncated) {
      return DriveImportFetchOutcome.error(
        driveImportFailure(
          'truncated_content',
          'Drive import content exceeded the import size limit.',
        ),
      );
    }
    if (result is ConnectorBinaryFileContentResult) {
      if (result.totalBytes > result.bytes.length) {
        return DriveImportFetchOutcome.error(
          driveImportFailure(
            'truncated_content',
            'Drive import content exceeded the import size limit.',
          ),
        );
      }
      if (result.bytes.length > _maxDriveImportBytes) {
        return DriveImportFetchOutcome.error(
          driveImportFailure(
            'file_too_large',
            'Drive import content exceeded the import size limit.',
          ),
        );
      }
      return DriveImportFetchOutcome.payload(
        DriveImportPayload(
          bytes: result.bytes,
          mimeType: _safeDriveImportMimeType(result.mimeType),
          contentKind: result.contentKind,
          fileName: result.fileName,
        ),
      );
    }
    if (result is ConnectorTextContentResult) {
      final bytes = utf8.encode(result.text);
      if (bytes.length > _maxDriveImportBytes) {
        return DriveImportFetchOutcome.error(
          driveImportFailure(
            'file_too_large',
            'Drive import content exceeded the import size limit.',
          ),
        );
      }
      return DriveImportFetchOutcome.payload(
        DriveImportPayload(
          bytes: bytes,
          mimeType: _safeDriveImportMimeType(result.mimeType) ?? 'text/plain',
          contentKind: result.contentKind,
        ),
      );
    }
    return DriveImportFetchOutcome.error(
      driveImportFailure(
        'unsupported_content_kind',
        'Drive import received unsupported content.',
      ),
    );
  } on ConnectorContentFetchException catch (error) {
    if (error.type == ConnectorContentFetchErrorType.cancelled) {
      throw const AgentCapabilityCancelledException();
    }
    final errorType = error.type.storageValue;
    return DriveImportFetchOutcome.error(
      driveImportFailure(errorType, 'Drive import content fetch failed.'),
    );
  }
}

AgentCapabilityResult driveImportFailure(String errorType, String message) {
  return AgentCapabilityResult(
    data: withConnectorAuthFamilyFields(
      {'status': 'failed', 'error_type': errorType, 'error': message},
      family: AgentConnectorFamily.drive,
      scopeClass: AgentConnectorScopeClass.read,
    ),
    error: 'Drive import failed: $errorType.',
  );
}

Map<String, dynamic> driveImportProvenance({
  required AgentCapabilityCall call,
  required DriveImportTarget target,
  required DriveImportPayload payload,
}) {
  return {
    'provider': ConnectorProviderType.googleDrive.storageValue,
    'account_id': target.accountId,
    'item_uuid': target.itemUuid,
    'import_source': 'connector',
    'import_kind': 'drive_file',
    'content_kind': payload.contentKind.storageValue,
    if (payload.mimeType != null) 'mime_type': payload.mimeType,
    'run_id': call.run.id,
    'byte_count': payload.bytes.length,
    'truncated': false,
  };
}

String? driveImportRequestedFileName(
  Object? raw, {
  required bool requireValidWhenPresent,
}) {
  if (raw == null) return null;
  final value = raw.toString().trim();
  if (value.isEmpty && !requireValidWhenPresent) return null;
  if (!isSafeFileNameArgument(value) || value.endsWith('.')) return null;
  return value;
}

String? driveImportFileName({
  required String? requestedFileName,
  required String? providerFileName,
  required String? mimeType,
}) {
  final raw =
      requestedFileName ?? _safeProviderDriveImportFileName(providerFileName);
  final base = raw ?? 'drive_import';
  final withExtension = _driveImportFileNameWithExtension(base, mimeType);
  if (!isSafeFileNameArgument(withExtension) || withExtension.endsWith('.')) {
    return null;
  }
  return withExtension;
}

String? _safeProviderDriveImportFileName(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (!isSafeFileNameArgument(trimmed) || trimmed.endsWith('.')) return null;
  return trimmed;
}

String _driveImportFileNameWithExtension(String fileName, String? mimeType) {
  if (RegExp(r'\.[A-Za-z0-9]{1,8}$').hasMatch(fileName)) return fileName;
  final extension = _driveImportExtensionForMime(mimeType);
  return extension == null ? fileName : '$fileName$extension';
}

String? _driveImportExtensionForMime(String? rawMime) {
  final mime = rawMime?.trim().toLowerCase();
  return switch (mime) {
    'text/plain' => '.txt',
    'text/markdown' => '.md',
    'text/csv' => '.csv',
    'text/html' => '.html',
    'application/json' => '.json',
    'application/xml' => '.xml',
    'application/pdf' => '.pdf',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document' =>
      '.docx',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' =>
      '.xlsx',
    'application/vnd.openxmlformats-officedocument.presentationml.presentation' =>
      '.pptx',
    'image/jpeg' || 'image/jpg' => '.jpg',
    'image/png' => '.png',
    'image/webp' => '.webp',
    _ => null,
  };
}

String? _safeDriveImportMimeType(String? rawMime) {
  final mime = rawMime?.trim().toLowerCase();
  if (mime == null || mime.isEmpty || !_isSafeConnectorMimeType(mime)) {
    return null;
  }
  return mime;
}

const _maxDriveImportBytes = 50 * 1024 * 1024;
const _maxDriveImportChars = 50 * 1024 * 1024;

int? positiveIntArgument(Object? raw) {
  final value = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  return value != null && value > 0 ? value : null;
}

int? optionalPositiveIntArgument(Object? raw) {
  if (raw == null) return null;
  return positiveIntArgument(raw);
}

int boundedPositiveIntArgument(
  Object? raw, {
  required int fallback,
  required int min,
  required int max,
}) {
  final value = positiveIntArgument(raw) ?? fallback;
  return value.clamp(min, max);
}

int boundedNonNegativeIntArgument(
  Object? raw, {
  required int fallback,
  required int min,
  required int max,
}) {
  final parsed = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  final value = parsed != null && parsed >= 0 ? parsed : fallback;
  return value.clamp(min, max);
}

ConnectorItemKind? driveMetadataKindArgument(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value == 'any') return null;
  return switch (value) {
    'file' => ConnectorItemKind.file,
    'folder' => ConnectorItemKind.folder,
    _ => ConnectorItemKind.unknown,
  };
}

ConnectorItemKind gmailInboxKindArgument(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty || value == 'messages') {
    return ConnectorItemKind.message;
  }
  return switch (value) {
    'message' => ConnectorItemKind.message,
    'threads' || 'thread' => ConnectorItemKind.thread,
    _ => ConnectorItemKind.unknown,
  };
}

DateTime? gmailSearchDateArgument(Object? raw) {
  if (raw == null) return null;
  if (raw is! String) return null;
  final value = raw.trim();
  final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(value);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  final month = int.tryParse(match.group(2)!);
  final day = int.tryParse(match.group(3)!);
  if (year == null || month == null || day == null) return null;
  final date = DateTime.utc(year, month, day);
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }
  return date;
}

Future<List<ConnectorAccount>> gmailSearchAccounts(
  ConnectorMetadataRepository repository, {
  required int? accountId,
}) async {
  if (accountId != null) {
    final account = await repository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null) return const [];
    if (account.status != ConnectorAccountStatuses.connected) return const [];
    final provider = ConnectorProviderType.fromStorageValue(account.provider);
    return provider == ConnectorProviderType.gmail ? [account] : const [];
  }

  final accounts = await repository.listAccounts(
    provider: ConnectorProviderType.gmail.storageValue,
    statuses: const [ConnectorAccountStatuses.connected],
  );
  return List.unmodifiable(
    accounts.where((account) => account.disconnectedAt == null),
  );
}

ConnectorMetadataSyncAccount gmailSearchAccount(ConnectorAccount account) {
  return ConnectorMetadataSyncAccount(
    id: account.id,
    accountUuid: account.accountUuid,
    providerAccountIdHash: account.providerAccountIdHash,
    provider: ConnectorProviderType.gmail,
    grantedScopes: decodeConnectorScopes(account.grantedScopesJson),
  );
}

Map<String, dynamic> gmailSearchResultData(ConnectorItem row) {
  final metadata = decodeConnectorItemMetadata(row.metadata);
  final labelIds = _metadataLabelIds(metadata['labelIds']);
  final snippet = ConnectorSnippet.tryCreate(row.snippet);
  return {
    'account_id': row.accountId,
    'item_uuid': row.itemUuid,
    'thread_item_uuid': row.itemUuid,
    'kind': ConnectorItemKind.thread.storageValue,
    'subject': normalizeConnectorDisplayText(row.title, maxChars: 512),
    'sender_summary': normalizeConnectorDisplayText(
      _metadataString(metadata['senderDisplaySummary']),
      maxChars: 255,
    ),
    'timestamp': row.providerUpdatedAt?.toUtc().toIso8601String(),
    'labels': labelIds,
    'label_count': _metadataInt(metadata['labelCount']) ?? labelIds.length,
    if (_metadataInt(metadata['messageCount']) != null)
      'message_count': _metadataInt(metadata['messageCount']),
    if (snippet != null) ...{
      'snippet': snippet.text,
      'snippet_source': _metadataString(
        metadata[ConnectorSnippetMetadataKeys.source],
      ),
      'snippet_refreshed_at': _metadataString(
        metadata[ConnectorSnippetMetadataKeys.refreshedAt],
      ),
      'snippet_stale': _isConnectorSnippetStale(
        snippet: snippet,
        providerUpdatedAt: row.providerUpdatedAt,
        snippetProviderUpdatedAt: _metadataDate(
          metadata[ConnectorSnippetMetadataKeys.providerUpdatedAt],
        ),
      ),
    },
  };
}

String? contactRecipientPurpose(Object? raw) {
  if (raw == null) return null;
  final value = raw.toString().trim().toLowerCase();
  return switch (value) {
    'email_to' || 'email_cc' || 'email_bcc' || 'calendar_attendees' => value,
    _ => null,
  };
}

DateTime? calendarReadDateTimeArgument(Object? raw) {
  if (raw is DateTime) return raw.toUtc();
  if (raw is! String) return null;
  final value = raw.trim();
  if (value.isEmpty) return null;
  final dateOnly = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(value);
  if (dateOnly != null) {
    final year = int.tryParse(dateOnly.group(1)!);
    final month = int.tryParse(dateOnly.group(2)!);
    final day = int.tryParse(dateOnly.group(3)!);
    if (year == null || month == null || day == null) return null;
    final date = DateTime.utc(year, month, day);
    if (date.year != year || date.month != month || date.day != day) {
      return null;
    }
    return date;
  }
  try {
    return DateTime.parse(value).toUtc();
  } on FormatException {
    return null;
  }
}

/// Carries the selected row only in the private connector recovery fields.
Map<String, dynamic> calendarAuthFailureFields(
  Map<String, dynamic> data, {
  required AgentConnectorScopeClass scopeClass,
  required String? accountRef,
  bool accountSelected = true,
}) {
  final reason = AgentConnectorAuthBlockedReason.fromJson(data['error_type']);
  if (reason == null) return data;
  return {
    ...data,
    ...connectorAuthFailureResultFields(
      reason: reason,
      family: AgentConnectorFamily.calendar,
      scopeClass: scopeClass,
      accountRef: accountRef,
    ),
    // A selected row that cannot be resolved must not fall back to the
    // Settings primary account, including when that integer ID is reused.
    if (accountSelected && accountRef == null)
      agentConnectorAccountRefResultKey: null,
  };
}

AgentCapabilityResult calendarNotConnectedFailure({
  required bool accountSelected,
  required String? accountRef,
}) {
  const message = 'No connected Google Calendar account found.';
  return AgentCapabilityResult(
    data: calendarAuthFailureFields(
      {'status': 'failed', 'error_type': 'not_connected', 'error': message},
      scopeClass: AgentConnectorScopeClass.read,
      accountRef: accountRef,
      accountSelected: accountSelected,
    ),
    error: message,
  );
}

Future<ConnectorAccount?> findCalendarAccount(
  ConnectorMetadataRepository repository,
  int accountId,
) async {
  final account = await repository.getAccount(accountId);
  return account?.provider == ConnectorProviderType.googleCalendar.storageValue
      ? account
      : null;
}

bool isConnectedCalendarAccount(ConnectorAccount account) =>
    account.status == ConnectorAccountStatuses.connected &&
    account.disconnectedAt == null;

Future<({List<ConnectorAccount> accounts, String? accountRef})>
calendarReadAccounts(
  ConnectorMetadataRepository repository, {
  required int? accountId,
}) async {
  if (accountId != null) {
    final account = await findCalendarAccount(repository, accountId);
    return (
      accounts: [
        if (account != null && isConnectedCalendarAccount(account)) account,
      ],
      accountRef: account?.accountUuid,
    );
  }

  final accounts = await repository.listAccounts(
    provider: ConnectorProviderType.googleCalendar.storageValue,
    statuses: const [ConnectorAccountStatuses.connected],
  );
  return (
    accounts: List<ConnectorAccount>.unmodifiable(
      accounts.where(isConnectedCalendarAccount),
    ),
    accountRef: null,
  );
}

ConnectorMetadataSyncAccount calendarReadAccount(ConnectorAccount account) {
  return ConnectorMetadataSyncAccount(
    id: account.id,
    accountUuid: account.accountUuid,
    providerAccountIdHash: account.providerAccountIdHash,
    provider: ConnectorProviderType.googleCalendar,
    grantedScopes: decodeConnectorScopes(account.grantedScopesJson),
  );
}

Map<String, dynamic> calendarReadResultData(ConnectorItem row) {
  final metadata = decodeConnectorItemMetadata(row.metadata);
  final snippet = ConnectorSnippet.tryCreate(row.snippet);
  return {
    'account_id': row.accountId,
    'item_uuid': row.itemUuid,
    'event_item_uuid': row.itemUuid,
    'kind': ConnectorItemKind.event.storageValue,
    'calendar_id_alias': _metadataString(metadata['calendarIdAlias']),
    'title': normalizeConnectorDisplayText(row.title, maxChars: 512),
    'start_time':
        _metadataString(metadata['startTime']) ??
        row.providerCreatedAt?.toUtc().toIso8601String(),
    'end_time': _metadataString(metadata['endTime']),
    'is_all_day': _metadataBool(metadata['isAllDay']) ?? false,
    'attendee_count': _metadataInt(metadata['attendeeCount']) ?? 0,
    'updated_at': row.providerUpdatedAt?.toUtc().toIso8601String(),
    if (_metadataString(metadata['timeZone']) != null)
      'time_zone': _metadataString(metadata['timeZone']),
    if (_metadataString(metadata['locationSummary']) != null)
      'location_summary': normalizeConnectorDisplayText(
        _metadataString(metadata['locationSummary']),
        maxChars: 256,
      ),
    if (snippet != null) ...{
      'snippet': snippet.text,
      'snippet_source': _metadataString(
        metadata[ConnectorSnippetMetadataKeys.source],
      ),
      'snippet_refreshed_at': _metadataString(
        metadata[ConnectorSnippetMetadataKeys.refreshedAt],
      ),
      'snippet_stale': _isConnectorSnippetStale(
        snippet: snippet,
        providerUpdatedAt: row.providerUpdatedAt,
        snippetProviderUpdatedAt: _metadataDate(
          metadata[ConnectorSnippetMetadataKeys.providerUpdatedAt],
        ),
      ),
    },
  };
}

String? calendarAvailabilityTimeZoneArgument(Object? raw) {
  if (raw == null) return 'UTC';
  if (raw is! String) return null;
  final value = normalizeGoogleCalendarTimeZone(raw);
  if (value == null) return null;
  if (value == 'Z' || value.toUpperCase() == 'UTC') return 'UTC';
  return value;
}

Set<String>? calendarAvailabilityAliases(List<Object?> rawGroups) {
  final aliases = <String>{};
  for (final raw in rawGroups) {
    if (raw == null) continue;
    if (raw is! List || raw.length > 20) return null;
    for (final value in raw) {
      final alias = normalizeGoogleCalendarAlias(value);
      if (alias == null) return null;
      aliases.add(alias);
      if (aliases.length > 20) return null;
    }
  }
  return aliases;
}

AgentCalendarWorkingHours? calendarAvailabilityWorkingHours({
  required Object? startRaw,
  required Object? endRaw,
  required Object? weekdaysRaw,
  required int offsetMinutes,
  int Function(DateTime utcInstant)? utcOffsetResolver,
}) {
  final start = _calendarTimeOfDayMinutes(startRaw) ?? 9 * 60;
  final end = _calendarTimeOfDayMinutes(endRaw) ?? 17 * 60;
  if (start < 0 || end <= start || end > 24 * 60) return null;
  final weekdays = _calendarWorkingDays(weekdaysRaw);
  if (weekdays == null) return null;
  return AgentCalendarWorkingHours(
    startMinuteOfDay: start,
    endMinuteOfDay: end,
    utcOffsetMinutes: offsetMinutes,
    weekdays: weekdays,
    utcOffsetResolver: utcOffsetResolver,
  );
}

int deviceUtcOffsetMinutes(DateTime utcInstant) {
  return utcInstant.toUtc().toLocal().timeZoneOffset.inMinutes;
}

int? _calendarTimeOfDayMinutes(Object? raw) {
  if (raw == null) return null;
  if (raw is! String) return -1;
  final match = RegExp(r'^(\d{2}):(\d{2})$').firstMatch(raw.trim());
  if (match == null) return -1;
  final hour = int.tryParse(match.group(1)!);
  final minute = int.tryParse(match.group(2)!);
  if (hour == null || minute == null) return -1;
  if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return -1;
  return hour * 60 + minute;
}

Set<int>? _calendarWorkingDays(Object? raw) {
  if (raw == null) return const {1, 2, 3, 4, 5};
  if (raw is! List || raw.length > 7) return null;
  final days = <int>{};
  for (final value in raw) {
    final day = value is num ? value.toInt() : int.tryParse('$value');
    if (day == null || day < 1 || day > 7) return null;
    days.add(day);
  }
  return days.isEmpty ? null : days;
}

/// Returns the fixed UTC offset requested via the timezone argument or the
/// start time's explicit offset, or null when neither carries one (IANA
/// names and bare local datetimes fall back to the device timezone).
int? calendarAvailabilityFixedOffsetMinutes({
  required Object? timezoneRaw,
  required Object? startTimeRaw,
}) {
  final timezoneOffset = _calendarOffsetMinutes(timezoneRaw);
  if (timezoneOffset != null) return timezoneOffset;
  return _calendarOffsetMinutes(startTimeRaw);
}

int? _calendarOffsetMinutes(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  if (value == 'Z' || value.toUpperCase() == 'UTC') return 0;
  final match = RegExp(r'([+-])(\d{2}):?(\d{2})(?:$|[^\d])').firstMatch(value);
  if (match == null) return null;
  final hours = int.tryParse(match.group(2)!);
  final minutes = int.tryParse(match.group(3)!);
  if (hours == null || minutes == null || hours > 23 || minutes > 59) {
    return null;
  }
  final total = hours * 60 + minutes;
  return match.group(1) == '-' ? -total : total;
}

Set<String>? safeGmailLabelIds(Object? raw) {
  if (raw == null) return const <String>{};
  if (raw is! List || raw.length > 20) return null;
  final values = <String>{};
  for (final item in raw) {
    if (item is! String) return null;
    final value = item.trim();
    if (value.isEmpty) continue;
    if (value.length > 64) return null;
    for (var i = 0; i < value.length; i++) {
      final code = value.codeUnitAt(i);
      final isDigit = code >= 0x30 && code <= 0x39;
      final isUpper = code >= 0x41 && code <= 0x5A;
      final isLower = code >= 0x61 && code <= 0x7A;
      final isSafePunctuation = code == 0x2D || code == 0x5F;
      if (!isDigit && !isUpper && !isLower && !isSafePunctuation) {
        return null;
      }
    }
    values.add(value);
  }
  return values;
}

Map<String, dynamic> decodeConnectorItemMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return const {};
  try {
    final decoded = jsonDecode(encoded);
    return decoded is Map<String, dynamic> ? decoded : const {};
  } on FormatException {
    return const {};
  }
}

List<String> _metadataLabelIds(Object? raw) {
  if (raw is! List) return const [];
  final labels = <String>[];
  final seen = <String>{};
  for (final value in raw) {
    if (value is! String) continue;
    final safe = safeGmailLabelIds([value]);
    if (safe == null || safe.isEmpty) continue;
    final label = safe.single;
    if (!seen.add(label)) continue;
    labels.add(label);
    if (labels.length >= 20) break;
  }
  return List.unmodifiable(labels);
}

String? _metadataString(Object? value) {
  return value is String ? value : null;
}

int? _metadataInt(Object? value) {
  if (value is int && value >= 0) return value;
  return null;
}

bool? _metadataBool(Object? value) {
  return value is bool ? value : null;
}

DateTime? _metadataDate(Object? value) {
  if (value is! String) return null;
  return DateTime.tryParse(value)?.toUtc();
}

bool _isConnectorSnippetStale({
  required ConnectorSnippet snippet,
  required DateTime? providerUpdatedAt,
  required DateTime? snippetProviderUpdatedAt,
}) {
  if (snippetProviderUpdatedAt == null) return true;
  final providerUpdatedUtc = providerUpdatedAt?.toUtc();
  if (providerUpdatedUtc == null) return false;
  return providerUpdatedUtc.isAfter(snippetProviderUpdatedAt);
}

Set<String>? safeConnectorMimeTypes(Object? raw) {
  if (raw == null) return const <String>{};
  if (raw is! List || raw.length > 20) return null;
  final values = <String>{};
  for (final item in raw) {
    if (item is! String) return null;
    final value = item.trim();
    if (value.isEmpty) continue;
    if (!_isSafeConnectorMimeType(value)) return null;
    values.add(value);
  }
  return values;
}

bool _isSafeConnectorMimeType(String value) {
  if (value.length > 127) return false;
  if (value.contains('://') || value.contains('?') || value.contains('&')) {
    return false;
  }
  if (_isBearerLikeConnectorSecret(value)) return false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpper = code >= 0x41 && code <= 0x5A;
    final isLower = code >= 0x61 && code <= 0x7A;
    final isPunctuation =
        code == 0x2F || // /
        code == 0x2D || // -
        code == 0x2B || // +
        code == 0x2E || // .
        code == 0x5F; // _
    if (!isDigit && !isUpper && !isLower && !isPunctuation) return false;
  }
  return value.contains('/');
}

String? safeConnectorSearchText(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString();
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x20) {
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
  if (normalized.isEmpty) return null;
  return normalized.length > 128 ? normalized.substring(0, 128) : normalized;
}

Future<ConnectorAccountSummary?> connectorAccount(
  connector_domain.ConnectorRepository repository,
  Map<int, ConnectorAccountSummary?> cache,
  int accountId,
) async {
  if (cache.containsKey(accountId)) return cache[accountId];
  final account = await repository.getAccount(accountId);
  cache[accountId] = account;
  return account;
}

String? connectorAccountAlias(ConnectorAccountSummary? account) {
  if (account == null) return null;
  return account.displayName ?? account.displayEmail;
}

String? safeConnectorItemUuid(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 64) return null;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpper = code >= 0x41 && code <= 0x5A;
    final isLower = code >= 0x61 && code <= 0x7A;
    final isSafePunctuation = code == 0x2D || code == 0x5F;
    if (!isDigit && !isUpper && !isLower && !isSafePunctuation) return null;
  }
  return value;
}

bool _isBearerLikeConnectorSecret(String value) {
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
