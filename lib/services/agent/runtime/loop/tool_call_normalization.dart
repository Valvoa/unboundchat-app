// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../session/session_message_identity.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

List<SessionToolCall> normalizeToolCalls(
  List<SessionToolCall> calls,
  Map<String, String> aliases, {
  required int maxDelegates,
}) {
  final result = <SessionToolCall>[];
  final pairs = <String>{};
  final ids = <String, int>{};
  // Provider identities keep precedence over generated duplicate suffixes.
  final reserved = {
    for (final call in calls)
      if (call.id.isNotEmpty) boundedSessionToolCallId(call.id),
  };
  final allocated = <String>{};
  var delegates = 0;
  const canonicalAliases = <String, String>{
    'cronjob_manage': 'cronjob',
    'process_manage': 'process',
    'todo': 'todo_list',
  };
  for (var index = 0; index < calls.length; index++) {
    final call = calls[index];
    final rawName =
        aliases[call.name] ?? canonicalAliases[call.name] ?? call.name;
    final name = boundedSessionToolName(rawName);
    if (name == 'delegate_task' && ++delegates > maxDelegates) continue;
    final args = _args(call.argumentsJson);
    final canonical = args == null
        ? call.argumentsJson
        : jsonEncode(_canonical(args));
    if (!pairs.add('$name|$canonical')) continue;
    final baseId = call.id.isEmpty
        ? 'call_${sha256.convert(utf8.encode('$name|$canonical|$index')).toString().substring(0, 12)}'
        : boundedSessionToolCallId(call.id);
    var ordinal = ids[baseId] ?? 1;
    var id = baseId;
    while (allocated.contains(id) ||
        (id != baseId && reserved.contains(id)) ||
        (call.id.isEmpty && reserved.contains(id))) {
      id = boundedSessionToolCallId('${baseId}_d${++ordinal}');
    }
    ids[baseId] = ordinal;
    allocated.add(id);
    result.add(SessionToolCall(id: id, name: name, argumentsJson: canonical));
  }
  return result;
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

Map<String, Object?>? _args(String raw) {
  try {
    final v = jsonDecode(raw);
    return v is Map<String, dynamic> ? v : null;
  } on FormatException catch (error) {
    AppLogger.instance.event(
      LogEvents.agentOrchestratorRunDegraded,
      fields: {'failureType': LogValue.errorType(error)},
    );
    return null;
  }
}
