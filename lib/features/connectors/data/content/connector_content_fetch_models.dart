// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/models/connector_models.dart';

enum ConnectorFetchedContentKind {
  text,
  binaryFile,
  mailThread,
  calendarDetails,
  contactDetails;

  String get storageValue {
    return switch (this) {
      ConnectorFetchedContentKind.text => 'text',
      ConnectorFetchedContentKind.binaryFile => 'binary_file',
      ConnectorFetchedContentKind.mailThread => 'mail_thread',
      ConnectorFetchedContentKind.calendarDetails => 'calendar_details',
      ConnectorFetchedContentKind.contactDetails => 'contact_details',
    };
  }
}

enum ConnectorContentFetchMode { preview, importFile }

enum ConnectorContentFetchErrorType {
  permissionNotConfirmed,
  invalidRequest,
  accountNotFound,
  itemNotFound,
  accountDisconnected,
  unsupportedProvider,
  unsupportedItemKind,
  unsupportedMimeType,
  missingProviderHandle,
  notConnected,
  scopeMissing,
  authUnavailable,
  transientNetwork,
  providerError,
  cancelled;

  String get storageValue {
    return switch (this) {
      ConnectorContentFetchErrorType.permissionNotConfirmed =>
        'permission_not_confirmed',
      ConnectorContentFetchErrorType.invalidRequest => 'invalid_request',
      ConnectorContentFetchErrorType.accountNotFound => 'account_not_found',
      ConnectorContentFetchErrorType.itemNotFound => 'item_not_found',
      ConnectorContentFetchErrorType.accountDisconnected =>
        'account_disconnected',
      ConnectorContentFetchErrorType.unsupportedProvider =>
        'unsupported_provider',
      ConnectorContentFetchErrorType.unsupportedItemKind =>
        'unsupported_item_kind',
      ConnectorContentFetchErrorType.unsupportedMimeType =>
        'unsupported_mime_type',
      ConnectorContentFetchErrorType.missingProviderHandle =>
        'missing_provider_handle',
      ConnectorContentFetchErrorType.notConnected => 'not_connected',
      ConnectorContentFetchErrorType.scopeMissing => 'scope_missing',
      ConnectorContentFetchErrorType.authUnavailable => 'auth_unavailable',
      ConnectorContentFetchErrorType.transientNetwork => 'transient_network',
      ConnectorContentFetchErrorType.providerError => 'provider_error',
      ConnectorContentFetchErrorType.cancelled => 'cancelled',
    };
  }
}

class ConnectorContentFetchException with LoggableError implements Exception {
  const ConnectorContentFetchException(this.type, [this.safeMessage])
    : provider = null;

  const ConnectorContentFetchException.withProvider(
    this.type, {
    this.safeMessage,
    this.provider,
  });

  final ConnectorContentFetchErrorType type;
  final String? safeMessage;

  /// Provider storage value ('drive', 'gmail', ...) when the failing account
  /// was resolved before the error; lets callers surface a targeted
  /// reconnect hint. Never carries account identifiers.
  final String? provider;

  @override
  String get errorCode => switch (type) {
    ConnectorContentFetchErrorType.permissionNotConfirmed =>
      AppErrorCode.connectorContentPermissionNotConfirmed,
    ConnectorContentFetchErrorType.invalidRequest =>
      AppErrorCode.connectorContentInvalidRequest,
    ConnectorContentFetchErrorType.accountNotFound =>
      AppErrorCode.connectorContentAccountNotFound,
    ConnectorContentFetchErrorType.itemNotFound =>
      AppErrorCode.connectorContentItemNotFound,
    ConnectorContentFetchErrorType.accountDisconnected =>
      AppErrorCode.connectorContentAccountDisconnected,
    ConnectorContentFetchErrorType.unsupportedProvider =>
      AppErrorCode.connectorContentUnsupportedProvider,
    ConnectorContentFetchErrorType.unsupportedItemKind =>
      AppErrorCode.connectorContentUnsupportedItemKind,
    ConnectorContentFetchErrorType.unsupportedMimeType =>
      AppErrorCode.connectorContentUnsupportedMimeType,
    ConnectorContentFetchErrorType.missingProviderHandle =>
      AppErrorCode.connectorContentMissingProviderHandle,
    ConnectorContentFetchErrorType.notConnected =>
      AppErrorCode.connectorContentNotConnected,
    ConnectorContentFetchErrorType.scopeMissing =>
      AppErrorCode.connectorContentScopeMissing,
    ConnectorContentFetchErrorType.authUnavailable =>
      AppErrorCode.connectorContentAuthUnavailable,
    ConnectorContentFetchErrorType.transientNetwork =>
      AppErrorCode.connectorContentTransientNetwork,
    ConnectorContentFetchErrorType.providerError =>
      AppErrorCode.connectorContentProviderError,
    ConnectorContentFetchErrorType.cancelled =>
      AppErrorCode.connectorContentCancelled,
  };

  @override
  Map<String, LogValue> get fields => {
    'fetchType': LogValue.name(type),
    if (provider case final provider?) 'provider': LogValue.token(provider),
  };

  @override
  String toString() {
    return 'ConnectorContentFetchException(${type.storageValue})';
  }
}

class ConnectorContentFetchRequest {
  const ConnectorContentFetchRequest({
    required this.accountId,
    required this.itemUuid,
    required this.connectorContentReadGranted,
    this.mode = ConnectorContentFetchMode.preview,
    this.maxChars,
    this.maxBytes,
    this.isCancelled,
  });

  final int accountId;
  final String itemUuid;

  /// Attestation that the caller checked the `connector_content_read`
  /// permission for the active run before requesting full content. The
  /// kernel is the enforcement point; this flag makes any future non-kernel
  /// caller bypass explicit instead of accidental, and the service refuses
  /// to fetch without it.
  final bool connectorContentReadGranted;

  final ConnectorContentFetchMode mode;
  final int? maxChars;
  final int? maxBytes;
  final bool Function()? isCancelled;
}

class ConnectorContentFetchCancellationToken {
  const ConnectorContentFetchCancellationToken([this._isCancelled]);

  final bool Function()? _isCancelled;

  bool get isCancelled => _isCancelled?.call() ?? false;

  void throwIfCancelled() {
    if (isCancelled) {
      throw const ConnectorContentFetchException(
        ConnectorContentFetchErrorType.cancelled,
      );
    }
  }
}

class ConnectorContentProviderRequest {
  const ConnectorContentProviderRequest({
    required this.accountId,
    required this.accountUuid,
    required this.providerAccountIdHash,
    required this.provider,
    required this.itemKind,
    required this.providerItemId,
    required this.grantedScopes,
    required this.mode,
    required this.maxChars,
    required this.maxBytes,
    required this.cancellationToken,
    this.parentProviderItemId,
    this.threadProviderItemId,
    this.title,
    this.mimeType,
  });

  final int accountId;
  final String accountUuid;
  final String providerAccountIdHash;
  final ConnectorProviderType provider;
  final ConnectorItemKind itemKind;
  final String providerItemId;
  final String? parentProviderItemId;
  final String? threadProviderItemId;
  final String? title;
  final String? mimeType;
  final List<String> grantedScopes;
  final ConnectorContentFetchMode mode;
  final int maxChars;
  final int maxBytes;
  final ConnectorContentFetchCancellationToken cancellationToken;
}

abstract class ConnectorContentFetchResult {
  const ConnectorContentFetchResult({
    required this.provider,
    required this.itemKind,
    required this.contentKind,
    required this.mimeType,
    required this.byteCount,
    required this.returnedChars,
    required this.totalChars,
    required this.truncated,
  });

  final ConnectorProviderType provider;
  final ConnectorItemKind itemKind;
  final ConnectorFetchedContentKind contentKind;
  final String? mimeType;
  final int byteCount;
  final int returnedChars;
  final int totalChars;
  final bool truncated;

  Map<String, dynamic> toAgentData();

  Map<String, dynamic> safeMetadata() {
    return {
      'provider': provider.storageValue,
      'item_kind': itemKind.storageValue,
      'content_kind': contentKind.storageValue,
      'status': 'success',
      'byte_count': byteCount,
      'returned_chars': returnedChars,
      'total_chars': totalChars,
      'truncated': truncated,
      if (mimeType != null) 'mime_type': mimeType,
    };
  }

  Map<String, dynamic> baseAgentData() => safeMetadata();
}

class ConnectorTextContentResult extends ConnectorContentFetchResult {
  const ConnectorTextContentResult({
    required super.provider,
    required super.itemKind,
    required this.text,
    required super.byteCount,
    required super.returnedChars,
    required super.totalChars,
    required super.truncated,
    super.mimeType,
  }) : super(contentKind: ConnectorFetchedContentKind.text);

  final String text;

  @override
  Map<String, dynamic> toAgentData() => {...baseAgentData(), 'content': text};
}

class ConnectorBinaryFileContentResult extends ConnectorContentFetchResult {
  ConnectorBinaryFileContentResult({
    required super.provider,
    required super.itemKind,
    required Uint8List bytes,
    required super.byteCount,
    required super.truncated,
    super.mimeType,
    this.fileName,
    int? totalBytes,
  }) : bytes = Uint8List.fromList(bytes),
       totalBytes = totalBytes ?? byteCount,
       super(
         contentKind: ConnectorFetchedContentKind.binaryFile,
         returnedChars: 0,
         totalChars: 0,
       );

  final Uint8List bytes;
  final int totalBytes;
  final String? fileName;

  Stream<List<int>> openByteStream() => Stream<List<int>>.value(bytes);

  @override
  Map<String, dynamic> safeMetadata() {
    return {
      ...super.safeMetadata(),
      'total_bytes': totalBytes,
      'returned_bytes': bytes.length,
    };
  }

  @override
  Map<String, dynamic> toAgentData() {
    return {
      ...safeMetadata(),
      if (fileName != null) 'file_name': fileName,
      'bytes_base64': base64Encode(bytes),
    };
  }
}

class ConnectorMailThreadContentResult extends ConnectorContentFetchResult {
  const ConnectorMailThreadContentResult({
    required super.provider,
    super.itemKind = ConnectorItemKind.message,
    required this.body,
    required this.messageCount,
    required super.byteCount,
    required super.returnedChars,
    required super.totalChars,
    required super.truncated,
    this.attachments = const [],
    this.attachmentCount = 0,
    super.mimeType = 'message/rfc822',
  }) : super(contentKind: ConnectorFetchedContentKind.mailThread);

  final String body;
  final int messageCount;
  final int attachmentCount;
  final List<ConnectorAttachmentMetadata> attachments;

  @override
  Map<String, dynamic> safeMetadata() {
    return {
      ...super.safeMetadata(),
      'message_count': messageCount,
      'attachment_count': attachmentCount,
      'returned_attachment_count': attachments.length,
    };
  }

  @override
  Map<String, dynamic> toAgentData() => {
    ...safeMetadata(),
    'content': body,
    if (attachments.isNotEmpty)
      'attachments': attachments
          .map((attachment) => attachment.toAgentData())
          .toList(growable: false),
  };
}

class ConnectorAttachmentMetadata {
  const ConnectorAttachmentMetadata({
    this.fileName,
    this.mimeType,
    this.sizeBytes,
  });

  final String? fileName;
  final String? mimeType;
  final int? sizeBytes;

  Map<String, dynamic> toAgentData() {
    return {
      if (fileName != null) 'file_name': fileName,
      if (mimeType != null) 'mime_type': mimeType,
      if (sizeBytes != null) 'size_bytes': sizeBytes,
    };
  }
}

class ConnectorCalendarDetailsContentResult
    extends ConnectorContentFetchResult {
  const ConnectorCalendarDetailsContentResult({
    required super.provider,
    required this.details,
    required this.fieldCount,
    required super.byteCount,
    required super.returnedChars,
    required super.totalChars,
    required super.truncated,
    super.mimeType,
  }) : super(
         itemKind: ConnectorItemKind.event,
         contentKind: ConnectorFetchedContentKind.calendarDetails,
       );

  final String details;
  final int fieldCount;

  @override
  Map<String, dynamic> safeMetadata() {
    return {...super.safeMetadata(), 'field_count': fieldCount};
  }

  @override
  Map<String, dynamic> toAgentData() => {...safeMetadata(), 'content': details};
}

class ConnectorContactDetailsContentResult extends ConnectorContentFetchResult {
  const ConnectorContactDetailsContentResult({
    required super.provider,
    required this.details,
    required this.fieldCount,
    required super.byteCount,
    required super.returnedChars,
    required super.totalChars,
    required super.truncated,
    super.mimeType,
  }) : super(
         itemKind: ConnectorItemKind.contact,
         contentKind: ConnectorFetchedContentKind.contactDetails,
       );

  final String details;
  final int fieldCount;

  @override
  Map<String, dynamic> safeMetadata() {
    return {...super.safeMetadata(), 'field_count': fieldCount};
  }

  @override
  Map<String, dynamic> toAgentData() => {...safeMetadata(), 'content': details};
}

abstract interface class ConnectorContentProviderClient {
  ConnectorProviderType get provider;

  Set<ConnectorItemKind> get supportedItemKinds;

  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  );
}
