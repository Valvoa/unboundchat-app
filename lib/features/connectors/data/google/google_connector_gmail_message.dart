// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../agent/domain/agent_email_draft.dart';

String rawGmailMimeMessage(AgentEmailDraft draft) {
  final normalized = draft.normalizedForSave();
  final headers = <String>[
    'MIME-Version: 1.0',
    'To: ${normalized.to.join(', ')}',
    if (normalized.cc.isNotEmpty) 'Cc: ${normalized.cc.join(', ')}',
    if (normalized.bcc.isNotEmpty) 'Bcc: ${normalized.bcc.join(', ')}',
    'Subject: ${_mimeHeaderText(normalized.subject)}',
    'Content-Type: text/plain; charset=UTF-8',
    'Content-Transfer-Encoding: 8bit',
  ];
  final body = normalized.body
      .replaceAll('\r\n', '\n')
      .replaceAll('\n', '\r\n');
  final raw = '${headers.join('\r\n')}\r\n\r\n$body';
  return base64Url.encode(utf8.encode(raw)).replaceAll('=', '');
}

String _mimeHeaderText(String value) {
  final normalized = value.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  if (normalized.runes.every((code) => code >= 0x20 && code <= 0x7E)) {
    return normalized;
  }
  return '=?UTF-8?B?${base64.encode(utf8.encode(normalized))}?=';
}
