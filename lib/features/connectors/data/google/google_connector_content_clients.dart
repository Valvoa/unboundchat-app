// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:http/http.dart' as http;

import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../content/connector_content_fetch_models.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';

final googleGmailContentClientProvider = Provider<GoogleGmailContentClient>((
  ref,
) {
  return GoogleGmailContentClient(
    ref.watch(googleConnectorClientFactoryProvider),
  );
});

final googleDriveContentClientProvider = Provider<GoogleDriveContentClient>((
  ref,
) {
  return GoogleDriveContentClient(
    ref.watch(googleConnectorClientFactoryProvider),
  );
});

final googleCalendarContentClientProvider =
    Provider<GoogleCalendarContentClient>((ref) {
      return GoogleCalendarContentClient(
        ref.watch(googleConnectorClientFactoryProvider),
      );
    });

final googleContactsContentClientProvider =
    Provider<GoogleContactsContentClient>((ref) {
      return GoogleContactsContentClient(
        ref.watch(googleConnectorClientFactoryProvider),
      );
    });

class GoogleGmailContentClient implements ConnectorContentProviderClient {
  GoogleGmailContentClient(this._clientFactory);

  static const _userId = 'me';
  static const _maxThreadMessages = 25;

  final GoogleConnectorClientFactory _clientFactory;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.gmail;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.message,
    ConnectorItemKind.thread,
  };

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) {
    return _mapGoogleErrors(() async {
      GoogleConnectorAuthorizedApi<google_gmail.GmailApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _clientFactory.gmailApi(
          operations: const [GoogleConnectorOperation.gmailContentRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: request.providerAccountIdHash,
          knownGrantedScopes: request.grantedScopes,
        );
        request.cancellationToken.throwIfCancelled();

        final messageIds = <String>[];
        var knownThreadMessageCount = 0;
        if (request.itemKind == ConnectorItemKind.thread) {
          final thread = await authorized.api.users.threads.get(
            _userId,
            request.providerItemId,
            format: 'metadata',
            $fields: 'messages/id',
          );
          request.cancellationToken.throwIfCancelled();
          for (final message
              in thread.messages ?? const <google_gmail.Message>[]) {
            final id = message.id?.trim();
            if (id != null && id.isNotEmpty) messageIds.add(id);
          }
          knownThreadMessageCount = messageIds.length;
        } else {
          messageIds.add(request.providerItemId);
          knownThreadMessageCount = 1;
        }

        final bodyParts = <String>[];
        final attachments = <ConnectorAttachmentMetadata>[];
        final budget = _GmailBodyDecodeBudget(request.maxBytes);
        var fetchedMessageCount = 0;
        var totalAttachmentCount = 0;
        var totalChars = 0;
        var truncated = knownThreadMessageCount > _maxThreadMessages;
        for (final messageId in messageIds.take(_maxThreadMessages)) {
          request.cancellationToken.throwIfCancelled();
          if (_joinedLength(bodyParts) >= request.maxChars ||
              budget.exhausted) {
            truncated = true;
            break;
          }
          final message = await authorized.api.users.messages.get(
            _userId,
            messageId,
            format: 'full',
            $fields: 'payload',
          );
          request.cancellationToken.throwIfCancelled();
          fetchedMessageCount++;
          final messageText = await _gmailMessageText(
            message,
            budget: budget,
            loadBody: (handle) async {
              request.cancellationToken.throwIfCancelled();
              final body = await authorized!.api.users.messages.attachments.get(
                _userId,
                messageId,
                handle,
              );
              request.cancellationToken.throwIfCancelled();
              return body.data;
            },
          );
          totalAttachmentCount += messageText.attachmentCount;
          for (final attachment in messageText.attachments) {
            if (attachments.length >= _maxGmailAttachmentMetadata) break;
            attachments.add(attachment);
          }
          truncated = truncated || messageText.truncated;
          if (messageText.text.isEmpty) continue;
          if (bodyParts.isNotEmpty) bodyParts.add('\n\n');
          final prefix = 'Message $fetchedMessageCount:\n';
          bodyParts.add(prefix);
          bodyParts.add(messageText.text);
          totalChars += prefix.length + messageText.totalChars;
          truncated = truncated || messageText.truncated;
          if (_joinedLength(bodyParts) >= request.maxChars) {
            truncated = true;
            break;
          }
        }
        if (fetchedMessageCount < knownThreadMessageCount) truncated = true;

        final joined = bodyParts.join();
        final clipped = _clipString(joined, request.maxChars);
        return ConnectorMailThreadContentResult(
          provider: provider,
          itemKind: request.itemKind,
          body: clipped.value,
          messageCount: fetchedMessageCount,
          attachments: List.unmodifiable(attachments),
          attachmentCount: totalAttachmentCount,
          mimeType: request.itemKind == ConnectorItemKind.thread
              ? 'application/vnd.google.gmail.thread'
              : 'message/rfc822',
          byteCount: _utf8ByteCount(clipped.value),
          returnedChars: clipped.value.length,
          totalChars: totalChars > joined.length ? totalChars : joined.length,
          truncated: truncated || clipped.truncated,
        );
      } finally {
        authorized?.close();
      }
    });
  }
}

class GoogleDriveContentClient implements ConnectorContentProviderClient {
  GoogleDriveContentClient(this._clientFactory);

  final GoogleConnectorClientFactory _clientFactory;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.googleDrive;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.file,
    ConnectorItemKind.document,
  };

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) {
    return _mapGoogleErrors(() async {
      GoogleConnectorAuthorizedApi<google_drive.DriveApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _clientFactory.driveApi(
          operations: const [GoogleConnectorOperation.driveContentRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: request.providerAccountIdHash,
          knownGrantedScopes: request.grantedScopes,
        );
        request.cancellationToken.throwIfCancelled();

        final mime = request.mimeType?.trim().toLowerCase();
        final exportMime = _googleWorkspaceExportMime(mime);
        if (exportMime != null) {
          final media = await authorized.api.files.export(
            request.providerItemId,
            exportMime,
            downloadOptions: google_drive.DownloadOptions.fullMedia,
          );
          request.cancellationToken.throwIfCancelled();
          final bytes = await _readMediaBytes(
            media,
            maxBytes: request.maxBytes,
            cancellationToken: request.cancellationToken,
          );
          if (request.mode == ConnectorContentFetchMode.importFile) {
            return ConnectorBinaryFileContentResult(
              provider: provider,
              itemKind: request.itemKind,
              bytes: bytes.bytes,
              byteCount: bytes.bytes.length,
              totalBytes: bytes.totalBytes,
              mimeType: exportMime,
              fileName: _safeExportFileName(request.title, exportMime),
              truncated: bytes.truncated,
            );
          }
          return _textResultFromBytes(
            provider: provider,
            itemKind: request.itemKind,
            bytes: bytes.bytes,
            totalBytes: bytes.totalBytes,
            mimeType: exportMime,
            maxChars: request.maxChars,
            truncated: bytes.truncated,
          );
        }

        final metadataObject = await authorized.api.files.get(
          request.providerItemId,
          supportsAllDrives: true,
          $fields: 'size',
        );
        final knownSize = metadataObject is google_drive.File
            ? int.tryParse(metadataObject.size ?? '')
            : null;
        request.cancellationToken.throwIfCancelled();
        final mediaObject = await authorized.api.files.get(
          request.providerItemId,
          supportsAllDrives: true,
          downloadOptions: google_drive.DownloadOptions.fullMedia,
        );
        if (mediaObject is! google_drive.Media) {
          throw const ConnectorContentFetchException(
            ConnectorContentFetchErrorType.providerError,
          );
        }
        request.cancellationToken.throwIfCancelled();
        final bytes = await _readMediaBytes(
          mediaObject,
          knownSize: knownSize,
          maxBytes: request.maxBytes,
          cancellationToken: request.cancellationToken,
        );
        if (request.mode == ConnectorContentFetchMode.importFile) {
          return ConnectorBinaryFileContentResult(
            provider: provider,
            itemKind: request.itemKind,
            bytes: bytes.bytes,
            byteCount: bytes.bytes.length,
            totalBytes: bytes.totalBytes,
            mimeType: mime,
            fileName: _safeFileName(request.title),
            truncated: bytes.truncated,
          );
        }
        if (_isDriveTextMime(mime)) {
          return _textResultFromBytes(
            provider: provider,
            itemKind: request.itemKind,
            bytes: bytes.bytes,
            totalBytes: bytes.totalBytes,
            mimeType: mime,
            maxChars: request.maxChars,
            truncated: bytes.truncated,
          );
        }
        return ConnectorBinaryFileContentResult(
          provider: provider,
          itemKind: request.itemKind,
          bytes: bytes.bytes,
          byteCount: bytes.bytes.length,
          totalBytes: bytes.totalBytes,
          mimeType: mime,
          fileName: _safeFileName(request.title),
          truncated: bytes.truncated,
        );
      } finally {
        authorized?.close();
      }
    });
  }
}

class GoogleCalendarContentClient implements ConnectorContentProviderClient {
  GoogleCalendarContentClient(this._clientFactory);

  final GoogleConnectorClientFactory _clientFactory;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.googleCalendar;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.event,
  };

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) {
    return _mapGoogleErrors(() async {
      GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _clientFactory.calendarApi(
          operations: const [GoogleConnectorOperation.calendarEventsRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: request.providerAccountIdHash,
          knownGrantedScopes: request.grantedScopes,
        );
        request.cancellationToken.throwIfCancelled();
        final event = await authorized.api.events.get(
          request.parentProviderItemId?.trim().isNotEmpty == true
              ? request.parentProviderItemId!.trim()
              : 'primary',
          request.providerItemId,
          maxAttendees: 50,
        );
        request.cancellationToken.throwIfCancelled();
        final details = _calendarEventDetails(event);
        final clipped = _clipString(details.text, request.maxChars);
        return ConnectorCalendarDetailsContentResult(
          provider: provider,
          details: clipped.value,
          fieldCount: details.fieldCount,
          byteCount: _utf8ByteCount(clipped.value),
          returnedChars: clipped.value.length,
          totalChars: details.text.length,
          truncated: clipped.truncated,
        );
      } finally {
        authorized?.close();
      }
    });
  }
}

class GoogleContactsContentClient implements ConnectorContentProviderClient {
  GoogleContactsContentClient(this._clientFactory);

  final GoogleConnectorClientFactory _clientFactory;

  @override
  ConnectorProviderType get provider => ConnectorProviderType.googleContacts;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.contact,
  };

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) {
    return _mapGoogleErrors(() async {
      GoogleConnectorAuthorizedApi<google_people.PeopleServiceApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _clientFactory.peopleApi(
          operations: const [GoogleConnectorOperation.contactsRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: request.providerAccountIdHash,
          knownGrantedScopes: request.grantedScopes,
        );
        request.cancellationToken.throwIfCancelled();
        final person = await authorized.api.people.get(
          request.providerItemId,
          personFields:
              'names,emailAddresses,phoneNumbers,organizations,addresses,'
              'biographies,birthdays,urls,events,nicknames,occupations,'
              'relations',
        );
        request.cancellationToken.throwIfCancelled();
        final details = _contactDetails(person);
        final clipped = _clipString(details.text, request.maxChars);
        return ConnectorContactDetailsContentResult(
          provider: provider,
          details: clipped.value,
          fieldCount: details.fieldCount,
          byteCount: _utf8ByteCount(clipped.value),
          returnedChars: clipped.value.length,
          totalChars: details.text.length,
          truncated: clipped.truncated,
        );
      } finally {
        authorized?.close();
      }
    });
  }
}

Future<T> _mapGoogleErrors<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on ConnectorContentFetchException {
    rethrow;
  } on GoogleConnectorAuthException catch (error) {
    throw ConnectorContentFetchException(_authErrorType(error.type));
  } on TimeoutException {
    throw const ConnectorContentFetchException(
      ConnectorContentFetchErrorType.transientNetwork,
    );
  } on http.ClientException {
    throw const ConnectorContentFetchException(
      ConnectorContentFetchErrorType.transientNetwork,
    );
  } catch (_) {
    throw const ConnectorContentFetchException(
      ConnectorContentFetchErrorType.providerError,
    );
  }
}

ConnectorContentFetchErrorType _authErrorType(
  GoogleConnectorAuthErrorType type,
) {
  return switch (type) {
    GoogleConnectorAuthErrorType.notConnected =>
      ConnectorContentFetchErrorType.notConnected,
    GoogleConnectorAuthErrorType.scopeMissing =>
      ConnectorContentFetchErrorType.scopeMissing,
    GoogleConnectorAuthErrorType.authUnavailable =>
      ConnectorContentFetchErrorType.authUnavailable,
    GoogleConnectorAuthErrorType.transientNetwork =>
      ConnectorContentFetchErrorType.transientNetwork,
    GoogleConnectorAuthErrorType.providerError ||
    GoogleConnectorAuthErrorType.userCancelled =>
      ConnectorContentFetchErrorType.providerError,
  };
}

const _maxGmailAttachmentMetadata = 20;

Future<_GmailMessageText> _gmailMessageText(
  google_gmail.Message message, {
  required _GmailBodyDecodeBudget budget,
  required Future<String?> Function(String handle) loadBody,
}) async {
  final plain = <google_gmail.MessagePart>[];
  final html = <google_gmail.MessagePart>[];
  final attachments = <ConnectorAttachmentMetadata>[];
  final attachmentCount = _collectGmailMessageParts(
    message.payload,
    plain: plain,
    html: html,
    attachments: attachments,
  );
  final selected = plain.isNotEmpty ? plain : html;
  final decodedParts = <String>[];
  var decodedBytes = 0;
  var truncated = budget.truncated;
  for (final part in selected) {
    if (budget.exhausted) {
      truncated = true;
      break;
    }
    var encoded = part.body?.data;
    if (encoded == null || encoded.isEmpty) {
      final handle = part.body?.attachmentId;
      final size = part.body?.size;
      // The JSON attachment endpoint cannot stream a prefix. Only fetch
      // declared bodies fitting the remaining shared decode/request budget.
      if (handle == null ||
          size == null ||
          size < 0 ||
          size > budget.remainingBytes ||
          !budget.admitBodyHandle()) {
        truncated = true;
        continue;
      }
      if (size == 0) continue;
      encoded = await loadBody(handle);
      if (encoded == null || encoded.isEmpty) {
        // The capability kernel reports this existing typed failure.
        throw const ConnectorContentFetchException(
          ConnectorContentFetchErrorType.providerError,
        );
      }
    }
    final decoded = _decodeBase64UrlText(
      encoded,
      maxBytes: budget.remainingBytes,
    );
    budget.consume(decoded.byteCount, truncated: decoded.truncated);
    decodedBytes += decoded.byteCount;
    truncated = truncated || decoded.truncated;
    final text = plain.isNotEmpty ? decoded.text : _stripHtml(decoded.text);
    final trimmed = text.trim();
    if (trimmed.isNotEmpty) decodedParts.add(trimmed);
  }
  final text = decodedParts.join('\n\n').trim();
  final totalChars = text.length;
  return _GmailMessageText(
    text: text,
    totalChars: totalChars,
    byteCount: decodedBytes == 0 ? _utf8ByteCount(text) : decodedBytes,
    truncated: truncated,
    attachments: List.unmodifiable(attachments),
    attachmentCount: attachmentCount,
  );
}

int _collectGmailMessageParts(
  google_gmail.MessagePart? part, {
  required List<google_gmail.MessagePart> plain,
  required List<google_gmail.MessagePart> html,
  required List<ConnectorAttachmentMetadata> attachments,
}) {
  if (part == null) return 0;
  var attachmentCount = 0;
  final mime = part.mimeType?.trim().toLowerCase();
  final data = part.body?.data;
  if (_isGmailAttachmentPart(part)) {
    final attachment = _gmailAttachmentMetadata(part);
    if (attachment != null &&
        attachments.length < _maxGmailAttachmentMetadata) {
      attachments.add(attachment);
    }
    // An attached MIME tree is entirely attachment content, including nested
    // text/plain descendants; it cannot participate in body selection.
    return 1;
  }
  if ((data != null && data.isNotEmpty) || part.body?.attachmentId != null) {
    if (mime == 'text/plain') {
      plain.add(part);
    } else if (mime == 'text/html') {
      html.add(part);
    }
  }
  for (final child in part.parts ?? const <google_gmail.MessagePart>[]) {
    attachmentCount += _collectGmailMessageParts(
      child,
      plain: plain,
      html: html,
      attachments: attachments,
    );
  }
  return attachmentCount;
}

bool _isGmailAttachmentPart(google_gmail.MessagePart part) {
  final fileName = part.filename?.trim();
  final dispositionAttachment =
      (part.headers ?? const <google_gmail.MessagePartHeader>[]).any(
        (header) =>
            header.name?.toLowerCase() == 'content-disposition' &&
            header.value?.trim().split(';').first.toLowerCase() == 'attachment',
      );
  final mime = part.mimeType?.trim().toLowerCase();
  return (fileName != null && fileName.isNotEmpty) ||
      dispositionAttachment ||
      ((part.body?.attachmentId?.trim().isNotEmpty ?? false) &&
          mime != 'text/plain' &&
          mime != 'text/html');
}

ConnectorAttachmentMetadata? _gmailAttachmentMetadata(
  google_gmail.MessagePart part,
) {
  if (!_isGmailAttachmentPart(part)) return null;
  final fileName = _safeFileName(part.filename);
  final mimeType = _safeAttachmentMimeType(part.mimeType);
  final sizeBytes = _safeAttachmentSize(part.body?.size);
  if (fileName == null && mimeType == null && sizeBytes == null) return null;
  return ConnectorAttachmentMetadata(
    fileName: fileName,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
  );
}

String? _safeAttachmentMimeType(String? value) {
  final trimmed = value?.trim().toLowerCase();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 127) {
    return null;
  }
  if (RegExp(r'[\x00-\x20\x7F]').hasMatch(trimmed)) return null;
  if (!RegExp(r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$').hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

int? _safeAttachmentSize(int? value) {
  if (value == null || value < 0) return null;
  return value;
}

_DecodedText _decodeBase64UrlText(String data, {required int maxBytes}) {
  if (maxBytes <= 0) {
    return const _DecodedText('', byteCount: 0, truncated: true);
  }
  final normalized = data.replaceAll('-', '+').replaceAll('_', '/').trim();
  final estimatedBytes = (normalized.length * 3) ~/ 4;
  var slice = normalized;
  var truncated = estimatedBytes > maxBytes;
  if (truncated) {
    final encodedLimit = ((maxBytes + 2) ~/ 3) * 4;
    final limit = encodedLimit < normalized.length
        ? encodedLimit
        : normalized.length;
    slice = normalized.substring(0, limit);
  }
  final remainder = slice.length % 4;
  if (remainder != 0) {
    slice = slice.padRight(slice.length + (4 - remainder), '=');
  }
  try {
    var bytes = base64.decode(slice);
    if (bytes.length > maxBytes) {
      bytes = Uint8List.fromList(bytes.take(maxBytes).toList(growable: false));
      truncated = true;
    }
    return _DecodedText(
      utf8.decode(bytes, allowMalformed: true),
      byteCount: bytes.length,
      truncated: truncated,
    );
  } on FormatException {
    return const _DecodedText('', byteCount: 0, truncated: true);
  }
}

class _GmailBodyDecodeBudget {
  _GmailBodyDecodeBudget(this.maxBytes);

  final int maxBytes;
  int _usedBytes = 0;
  int _bodyHandlesRead = 0;
  bool truncated = false;

  bool admitBodyHandle() => _bodyHandlesRead++ < 20;

  int get remainingBytes {
    final remaining = maxBytes - _usedBytes;
    return remaining < 0 ? 0 : remaining;
  }

  bool get exhausted => remainingBytes <= 0;

  void consume(int byteCount, {required bool truncated}) {
    _usedBytes += byteCount;
    if (truncated || _usedBytes >= maxBytes) {
      this.truncated = truncated || _usedBytes > maxBytes;
    }
  }
}

Future<_MediaBytes> _readMediaBytes(
  google_drive.Media? media, {
  required int maxBytes,
  required ConnectorContentFetchCancellationToken cancellationToken,
  int? knownSize,
}) async {
  if (media == null) {
    throw const ConnectorContentFetchException(
      ConnectorContentFetchErrorType.providerError,
    );
  }
  final bytes = BytesBuilder(copy: false);
  var totalBytes = 0;
  var truncated = false;
  await for (final chunk in media.stream) {
    cancellationToken.throwIfCancelled();
    totalBytes += chunk.length;
    final remaining = maxBytes - bytes.length;
    if (remaining > 0) {
      // Typed chunks avoid the word-per-byte cost of a growable List<int>.
      // Copy only a prefix on overflow, without retaining its large backing
      // chunk through a view or converting an arbitrarily large List<int>.
      if (chunk.length <= remaining) {
        bytes.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
      } else {
        bytes.add(Uint8List(remaining)..setRange(0, remaining, chunk));
      }
    }
    if (chunk.length > remaining) {
      truncated = true;
      // Breaking await-for cancels the download subscription. One extra byte
      // (or chunk) establishes overflow without draining the provider stream.
      break;
    }
  }
  for (final size in [media.length, knownSize]) {
    if (size != null && size > totalBytes) totalBytes = size;
  }
  if (totalBytes > bytes.length) truncated = true;
  return _MediaBytes(bytes.takeBytes(), totalBytes, truncated);
}

ConnectorTextContentResult _textResultFromBytes({
  required ConnectorProviderType provider,
  required ConnectorItemKind itemKind,
  required Uint8List bytes,
  required int totalBytes,
  required String? mimeType,
  required int maxChars,
  required bool truncated,
}) {
  final text = utf8.decode(bytes, allowMalformed: true);
  final clipped = _clipString(text, maxChars);
  return ConnectorTextContentResult(
    provider: provider,
    itemKind: itemKind,
    text: clipped.value,
    mimeType: mimeType,
    byteCount: _utf8ByteCount(clipped.value),
    returnedChars: clipped.value.length,
    totalChars: text.length,
    truncated: truncated || clipped.truncated || totalBytes > bytes.length,
  );
}

String? _googleWorkspaceExportMime(String? mime) {
  return switch (mime) {
    'application/vnd.google-apps.document' => 'text/plain',
    'application/vnd.google-apps.presentation' => 'text/plain',
    'application/vnd.google-apps.spreadsheet' => 'text/csv',
    _ => null,
  };
}

bool _isDriveTextMime(String? mime) {
  return mime == 'text/plain' ||
      mime == 'text/markdown' ||
      mime == 'text/csv' ||
      mime == 'text/html' ||
      mime == 'application/json' ||
      mime == 'application/xml';
}

_StructuredText _calendarEventDetails(google_calendar.Event event) {
  final lines = <String>[];
  var fieldCount = 0;

  void add(String label, Object? value) {
    final text = value?.toString().trim();
    if (text == null || text.isEmpty) return;
    lines.add('$label: $text');
    fieldCount++;
  }

  add('Summary', event.summary);
  add('Status', event.status);
  add('Start', _calendarDateTime(event.start));
  add('End', _calendarDateTime(event.end));
  add('Location', event.location);
  add('Description', event.description);
  add('Organizer', _calendarOrganizer(event.organizer));
  add('Creator', _calendarCreator(event.creator));
  final attendees = event.attendees
      ?.take(50)
      .map(_calendarAttendee)
      .where((value) => value.isNotEmpty)
      .join('\n');
  add('Attendees', attendees);
  return _StructuredText(lines.join('\n'), fieldCount);
}

String? _calendarDateTime(google_calendar.EventDateTime? value) {
  if (value == null) return null;
  final dateTime = value.dateTime?.toUtc().toIso8601String();
  final date = value.date?.toIso8601String();
  final zone = value.timeZone;
  return [dateTime ?? date, zone].whereType<String>().join(' ');
}

String _calendarCreator(google_calendar.EventCreator? value) {
  if (value == null) return '';
  return [value.displayName, value.email].whereType<String>().join(' ');
}

String _calendarOrganizer(google_calendar.EventOrganizer? value) {
  if (value == null) return '';
  return [value.displayName, value.email].whereType<String>().join(' ');
}

String _calendarAttendee(google_calendar.EventAttendee value) {
  return [
    value.displayName,
    value.email,
    value.responseStatus,
  ].whereType<String>().join(' ');
}

_StructuredText _contactDetails(google_people.Person person) {
  final lines = <String>[];
  var fieldCount = 0;

  void add(String label, Iterable<String?>? values) {
    final safeValues = values
        ?.map((value) => value?.trim())
        .whereType<String>()
        .where((value) => value.isNotEmpty)
        .take(50)
        .toList(growable: false);
    if (safeValues == null || safeValues.isEmpty) return;
    lines.add('$label: ${safeValues.join('; ')}');
    fieldCount += safeValues.length;
  }

  add('Names', person.names?.map((value) => value.displayName));
  add('Nicknames', person.nicknames?.map((value) => value.value));
  add('Emails', person.emailAddresses?.map((value) => value.value));
  add('Phones', person.phoneNumbers?.map((value) => value.value));
  add(
    'Organizations',
    person.organizations?.map(
      (value) => [value.name, value.title].whereType<String>().join(' '),
    ),
  );
  add('Occupations', person.occupations?.map((value) => value.value));
  add('Addresses', person.addresses?.map((value) => value.formattedValue));
  add('Biographies', person.biographies?.map((value) => value.value));
  add('Urls', person.urls?.map((value) => value.value));
  add('Relations', person.relations?.map((value) => value.person));
  return _StructuredText(lines.join('\n'), fieldCount);
}

String _stripHtml(String value) {
  return value
      .replaceAll(
        RegExp(
          r'<(script|style)[^>]*>.*?</\1>',
          caseSensitive: false,
          dotAll: true,
        ),
        ' ',
      )
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

String? _safeFileName(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 160) return null;
  if (trimmed.contains('/') || trimmed.contains(r'\')) return null;
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(trimmed)) return null;
  return trimmed;
}

String? _safeExportFileName(String? value, String mimeType) {
  final safe = _safeFileName(value);
  if (safe == null) return null;
  final extension = _exportExtensionForMime(mimeType);
  if (extension == null) return safe;
  final lower = safe.toLowerCase();
  if (lower.endsWith(extension)) return safe;
  if (RegExp(r'\.[A-Za-z0-9]{1,8}$').hasMatch(safe)) return safe;
  return '$safe$extension';
}

String? _exportExtensionForMime(String mimeType) {
  return switch (mimeType.toLowerCase()) {
    'text/plain' => '.txt',
    'text/csv' => '.csv',
    _ => null,
  };
}

int _joinedLength(List<String> values) {
  var total = 0;
  for (final value in values) {
    total += value.length;
  }
  return total;
}

_ClippedString _clipString(String value, int maxChars) {
  if (value.length <= maxChars) {
    return _ClippedString(value, false);
  }
  return _ClippedString(value.substring(0, maxChars), true);
}

int _utf8ByteCount(String value) {
  return utf8.encode(value).length;
}

class _DecodedText {
  const _DecodedText(
    this.text, {
    required this.byteCount,
    required this.truncated,
  });

  final String text;
  final int byteCount;
  final bool truncated;
}

class _GmailMessageText {
  const _GmailMessageText({
    required this.text,
    required this.totalChars,
    required this.byteCount,
    required this.truncated,
    required this.attachments,
    required this.attachmentCount,
  });

  final String text;
  final int totalChars;
  final int byteCount;
  final bool truncated;
  final List<ConnectorAttachmentMetadata> attachments;
  final int attachmentCount;
}

class _MediaBytes {
  const _MediaBytes(this.bytes, this.totalBytes, this.truncated);

  final Uint8List bytes;
  final int totalBytes;
  final bool truncated;
}

class _StructuredText {
  const _StructuredText(this.text, this.fieldCount);

  final String text;
  final int fieldCount;
}

class _ClippedString {
  const _ClippedString(this.value, this.truncated);

  final String value;
  final bool truncated;
}
