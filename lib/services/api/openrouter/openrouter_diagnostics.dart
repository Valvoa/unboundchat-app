// SPDX-License-Identifier: MIT
part of 'openrouter_client.dart';

Map<String, LogValue> _openRouterFields({
  String? operation,
  String? phase,
  String? modelId,
  String? errorCode,
  int? statusCode,
  Enum? dioType,
  Map<String, LogValue> extra = const {},
}) => {
  if (operation != null) 'operation': LogValue.token(operation),
  'provider': LogValue.token('openrouter'),
  if (phase != null) 'phase': LogValue.token(phase),
  if (modelId != null) 'modelId': LogValue.token(modelId),
  if (errorCode != null) 'errorCode': LogValue.errorCode(errorCode),
  if (statusCode != null) 'statusCode': LogValue.number(statusCode),
  if (dioType != null) 'dioType': LogValue.name(dioType),
  ...extra,
};
