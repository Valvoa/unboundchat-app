// SPDX-License-Identifier: MIT
import 'package:googleapis/gmail/v1.dart' as google_gmail;

import '../../domain/models/connector_models.dart';
import '../sync/connector_metadata_sync_models.dart';

const googleGmailMetadataHeaders = ['Subject', 'From', 'Date'];

ConnectorMetadataSyncItem? googleGmailMessageSyncItem(
  google_gmail.Message message, {
  required String fallbackMessageId,
}) {
  final providerItemId = message.id ?? fallbackMessageId;
  if (providerItemId.isEmpty) return null;
  final headers = message.payload?.headers;
  final labels = _gmailLabelIds(message.labelIds);
  final sender = _senderDisplaySummary(_headerValue(headers, 'From'));
  return ConnectorMetadataSyncItem(
    kind: ConnectorItemKind.message,
    providerItemId: providerItemId,
    threadProviderItemId: message.threadId,
    title: _headerValue(headers, 'Subject'),
    mimeType: 'message/rfc822',
    providerCreatedAt: _gmailInternalDate(message.internalDate),
    providerUpdatedAt: _gmailInternalDate(message.internalDate),
    snippet: message.snippet,
    stableHashSource:
        '${message.historyId ?? ''}:${message.internalDate ?? ''}:'
        '${message.sizeEstimate ?? 0}',
    versionToken: message.historyId,
    metadata: {
      'labelCount': message.labelIds?.length ?? 0,
      if (labels.isNotEmpty) 'labelIds': labels,
      ...sender == null
          ? const <String, dynamic>{}
          : {'senderDisplaySummary': sender},
      'hasThread': message.threadId != null,
    },
  );
}

ConnectorMetadataSyncItem? googleGmailThreadSyncItem(
  google_gmail.Thread thread, {
  required String fallbackThreadId,
}) {
  final providerItemId = thread.id ?? fallbackThreadId;
  if (providerItemId.isEmpty) return null;
  final messages = thread.messages ?? const <google_gmail.Message>[];
  final latestMessage = _latestMessage(messages);
  final earliestMessage = _earliestMessage(messages);
  final latestHeaders = latestMessage?.payload?.headers;
  final fallbackHeaders = messages.isEmpty
      ? null
      : messages.first.payload?.headers;
  final labels = _gmailLabelIds(
    messages.expand((message) => message.labelIds ?? const <String>[]),
  );
  final sender = _senderDisplaySummary(_headerValue(latestHeaders, 'From'));
  return ConnectorMetadataSyncItem(
    kind: ConnectorItemKind.thread,
    providerItemId: providerItemId,
    title:
        _headerValue(latestHeaders, 'Subject') ??
        _headerValue(fallbackHeaders, 'Subject'),
    mimeType: 'application/vnd.google.gmail.thread',
    providerCreatedAt: _gmailInternalDate(earliestMessage?.internalDate),
    providerUpdatedAt: _gmailInternalDate(latestMessage?.internalDate),
    snippet: thread.snippet ?? latestMessage?.snippet,
    stableHashSource:
        '${thread.historyId ?? ''}:${latestMessage?.internalDate ?? ''}:'
        '${messages.length}',
    versionToken: thread.historyId,
    metadata: {
      'labelCount': labels.length,
      if (labels.isNotEmpty) 'labelIds': labels,
      ...sender == null
          ? const <String, dynamic>{}
          : {'senderDisplaySummary': sender},
      'messageCount': messages.length,
    },
  );
}

String? _headerValue(
  List<google_gmail.MessagePartHeader>? headers,
  String name,
) {
  if (headers == null) return null;
  for (final header in headers) {
    if (header.name?.toLowerCase() == name.toLowerCase()) {
      return header.value;
    }
  }
  return null;
}

DateTime? _gmailInternalDate(String? value) {
  if (value == null) return null;
  final millis = int.tryParse(value);
  if (millis == null) return null;
  return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
}

List<String> _gmailLabelIds(Iterable<String>? rawLabels) {
  if (rawLabels == null) return const [];
  final labels = <String>[];
  final seen = <String>{};
  for (final raw in rawLabels) {
    final label = _safeGmailLabelId(raw);
    if (label == null || !seen.add(label)) continue;
    labels.add(label);
    if (labels.length >= 20) break;
  }
  labels.sort();
  return List.unmodifiable(labels);
}

String? _safeGmailLabelId(String raw) {
  final label = raw.trim();
  if (label.isEmpty || label.length > 64) return null;
  for (var i = 0; i < label.length; i++) {
    final code = label.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpper = code >= 0x41 && code <= 0x5A;
    final isLower = code >= 0x61 && code <= 0x7A;
    final isSafePunctuation = code == 0x2D || code == 0x5F;
    if (!isDigit && !isUpper && !isLower && !isSafePunctuation) return null;
  }
  return label;
}

google_gmail.Message? _latestMessage(List<google_gmail.Message> messages) {
  google_gmail.Message? latest;
  DateTime? latestDate;
  for (final message in messages) {
    final date = _gmailInternalDate(message.internalDate);
    if (latest == null ||
        (date != null && (latestDate == null || date.isAfter(latestDate)))) {
      latest = message;
      latestDate = date;
    }
  }
  return latest;
}

google_gmail.Message? _earliestMessage(List<google_gmail.Message> messages) {
  google_gmail.Message? earliest;
  DateTime? earliestDate;
  for (final message in messages) {
    final date = _gmailInternalDate(message.internalDate);
    if (earliest == null ||
        (date != null &&
            (earliestDate == null || date.isBefore(earliestDate)))) {
      earliest = message;
      earliestDate = date;
    }
  }
  return earliest;
}

String? _senderDisplaySummary(String? raw) {
  final normalized = normalizeConnectorDisplayText(raw, maxChars: 255);
  if (normalized == null) return null;
  final emailPattern = RegExp(
    r'[A-Z0-9._%+-]+@([A-Z0-9.-]+\.[A-Z]{2,})',
    caseSensitive: false,
  );
  final emailMatch = emailPattern.firstMatch(normalized);
  final domain = emailMatch?.group(1)?.toLowerCase();
  final display = normalized
      .replaceAll(emailPattern, ' ')
      .replaceAll(RegExp(r'["<>]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (domain != null && display.isNotEmpty) return '$display @$domain';
  if (domain != null) return '@$domain';
  return normalized;
}
