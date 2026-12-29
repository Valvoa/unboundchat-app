// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/rendering.dart' show RendererBinding;

import 'package:file_picker/file_picker.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/app_directories.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/chat/domain/agent_message_metadata.dart';
import '../../features/chat/domain/message_sentinels.dart';
import '../../features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import '../../features/chat/domain/repositories/conversation_repository.dart';
import '../../features/chat/domain/repositories/message_repository.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../analytics/engagement_analytics_service.dart';
import '../document/pdf_document_fonts.dart';
import '../logging/log_events.dart';
import '../logging/app_logger.dart';
import '../logging/log_fields.dart';

/// Export formats
enum ExportFormat {
  json('JSON', 'json', 'Structured data format'),
  markdown('Markdown', 'md', 'Readable text format'),
  plainText('Plain Text', 'txt', 'Simple text format'),
  pdf('PDF', 'pdf', 'Portable document format');

  final String displayName;
  final String extension;
  final String description;
  const ExportFormat(this.displayName, this.extension, this.description);
}

/// Extension to get localized names for export formats
extension ExportFormatL10n on ExportFormat {
  /// Get localized display name
  String getDisplayName(AppLocalizations l10n) {
    switch (this) {
      case ExportFormat.json:
        return l10n.exportFormatJson;
      case ExportFormat.markdown:
        return l10n.exportFormatMarkdown;
      case ExportFormat.plainText:
        return l10n.exportFormatPlainText;
      case ExportFormat.pdf:
        return l10n.exportFormatPdf;
    }
  }

  /// Get localized description
  String getDescription(AppLocalizations l10n) {
    switch (this) {
      case ExportFormat.json:
        return l10n.exportFormatJsonDesc;
      case ExportFormat.markdown:
        return l10n.exportFormatMarkdownDesc;
      case ExportFormat.plainText:
        return l10n.exportFormatPlainTextDesc;
      case ExportFormat.pdf:
        return l10n.exportFormatPdfDesc;
    }
  }
}

/// Thrown when an export's captured local-data graph is no longer active.
final class StaleExportOperationException
    with LoggableError
    implements Exception {
  const StaleExportOperationException();

  @override
  String get errorCode => AppErrorCode.exportOperationStale;

  @override
  String toString() => 'Export operation no longer belongs to the active graph';
}

/// Platform I/O boundary kept injectable for deterministic publication tests.
abstract interface class ExportPlatformAdapter {
  bool get usesSaveDialog;

  Future<String?> saveFile({
    required Uint8List bytes,
    required String fileName,
    required String extension,
  });

  Future<Directory> cacheDirectory(LocalDataIdentity identity);

  Future<void> shareFile({required File file, required String subject});
}

final class _DefaultExportPlatformAdapter implements ExportPlatformAdapter {
  const _DefaultExportPlatformAdapter();

  @override
  bool get usesSaveDialog =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  @override
  Future<String?> saveFile({
    required Uint8List bytes,
    required String fileName,
    required String extension,
  }) {
    return NativeDialogScope.run(
      () => FilePicker.saveFile(
        dialogTitle: 'Save Export',
        fileName: fileName,
        type: FileType.custom,
        allowedExtensions: [extension],
        bytes: bytes,
      ),
    );
  }

  @override
  Future<Directory> cacheDirectory(LocalDataIdentity identity) {
    return AppDirectories.getCacheDirectory(identity: identity);
  }

  @override
  Future<void> shareFile({required File file, required String subject}) async {
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path)],
        subject: subject,
        sharePositionOrigin: _shareOrigin(),
      ),
    );
  }
}

Rect? _shareOrigin() {
  final view = RendererBinding.instance.platformDispatcher.implicitView;
  if (view == null) return null;
  final size = view.physicalSize / view.devicePixelRatio;
  if (size.width <= 0 || size.height <= 0) return null;
  return Rect.fromLTWH(size.width / 2, size.height / 2, 1, 1);
}

final exportPlatformAdapterProvider = Provider<ExportPlatformAdapter>(
  (_) => const _DefaultExportPlatformAdapter(),
);

/// Invalidated whenever the active identity or its database graph is rebuilt.
final class ExportGraphGeneration {
  ExportGraphGeneration(this.identity);

  final LocalDataIdentity identity;
  bool _isActive = true;

  bool get isActive => _isActive;

  void invalidate() => _isActive = false;
}

final exportGraphGenerationProvider = Provider<ExportGraphGeneration>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  ref.watch(databaseProvider);
  final generation = ExportGraphGeneration(identity);
  ref.onDispose(generation.invalidate);
  return generation;
});

/// Service for exporting conversations
class ExportService {
  ExportService({
    required Ref ref,
    required LocalDataIdentity identity,
    required ExportGraphGeneration graphGeneration,
    required ConversationRepository conversationRepository,
    required MessageRepository messageRepository,
    required AgentRunRepository agentRunRepository,
    required LocalDataExportOperationBarrier operationBarrier,
    required ExportPlatformAdapter platformAdapter,
  }) : _ref = ref,
       _identity = identity,
       _graphGeneration = graphGeneration,
       _conversationRepository = conversationRepository,
       _messageRepository = messageRepository,
       _agentRunRepository = agentRunRepository,
       _operationBarrier = operationBarrier,
       _platformAdapter = platformAdapter;

  final Ref _ref;
  final LocalDataIdentity _identity;
  final ExportGraphGeneration _graphGeneration;
  final ConversationRepository _conversationRepository;
  final MessageRepository _messageRepository;
  final AgentRunRepository _agentRunRepository;
  final LocalDataExportOperationBarrier _operationBarrier;
  final ExportPlatformAdapter _platformAdapter;

  Future<T> _runBound<T>(Future<T> Function() operation) async {
    if (_ref.read(localDataPartitionAccessProvider) !=
        LocalDataPartitionAccess.ready) {
      throw const StaleExportOperationException();
    }
    _assertCurrentGraph();
    final lease = _operationBarrier.begin();
    try {
      _assertCurrentGraph();
      return await operation();
    } finally {
      lease.release();
    }
  }

  void _assertCurrentGraph() {
    if (!_graphGeneration.isActive || _graphGeneration.identity != _identity) {
      throw const StaleExportOperationException();
    }
  }

  /// A document set in the app's bundled fonts: Inter for Latin, Cyrillic
  /// and Greek, with the Noto fallbacks for the other scripts.
  ///
  /// Nothing is fetched: the fonts ship with the app, so an export is the same
  /// offline as online and contacts no font service. A missing asset fails the
  /// export with [PdfFontAssetLoadException] rather than falling back to a
  /// Latin-only standard font that drops every other character.
  Future<pw.Document> _newPdfDocument() async =>
      pw.Document(theme: await PdfDocumentFonts.bundled.loadTheme());

  /// The theme supplies the fonts; [bold] picks its bold face.
  pw.TextStyle _textStyle({
    double fontSize = 11,
    PdfColor? color,
    bool bold = false,
  }) {
    return pw.TextStyle(
      fontSize: fontSize,
      color: color,
      fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
    );
  }

  /// Loads a conversation's messages and resolves agent-run placeholders so
  /// exports read like the chat: agent responses live on the run row
  /// (`agentRuns.resultMarkdown`), not on their empty assistant message, and
  /// attachment-only sends store a sentinel instead of user text.
  Future<List<Message>> _loadExportMessages(int conversationId) async {
    final messages = await _messageRepository.getMessages(conversationId);

    final syncIds = <String>{};
    for (final message in messages) {
      if (message.role == MessageRole.assistant &&
          message.content.trim().isEmpty) {
        final syncId = agentRunSyncIdFromRequestMetadata(
          message.requestMetadata,
        );
        if (syncId != null) syncIds.add(syncId);
      }
    }
    final runs = syncIds.isEmpty
        ? const <String, AgentRun>{}
        : await _agentRunRepository.getRunsBySyncIds(syncIds);

    return [
      for (final message in messages)
        if (isAttachmentOnlyMessageContent(message.content.trim()))
          message.copyWith(content: '[attachments]')
        else if (message.role == MessageRole.assistant &&
            message.content.trim().isEmpty)
          message.copyWith(
            content:
                runs[agentRunSyncIdFromRequestMetadata(message.requestMetadata)]
                    ?.resultMarkdown
                    ?.trim() ??
                (agentRunSyncIdFromRequestMetadata(message.requestMetadata) !=
                        null
                    ? '[agent response unavailable on this device]'
                    : message.content),
          )
        else
          message,
    ];
  }

  /// Export a single conversation to string (for text formats)
  Future<String> exportConversation(
    Conversation conversation,
    ExportFormat format,
  ) {
    return _runBound(() async {
      final messages = await _loadExportMessages(conversation.id);
      _assertCurrentGraph();

      switch (format) {
        case ExportFormat.json:
          return _exportToJson(conversation, messages);
        case ExportFormat.markdown:
          return _exportToMarkdown(conversation, messages);
        case ExportFormat.plainText:
          return _exportToPlainText(conversation, messages);
        case ExportFormat.pdf:
          throw UnsupportedError('Use exportConversationToPdf for PDF export');
      }
    });
  }

  /// Export a single conversation to PDF
  Future<List<int>> exportConversationToPdf(Conversation conversation) {
    return _runBound(() async {
      final messages = await _loadExportMessages(conversation.id);
      _assertCurrentGraph();
      final bytes = await _exportToPdf(conversation, messages);
      _assertCurrentGraph();
      return bytes;
    });
  }

  /// Export and share/save a conversation (platform-aware)
  /// On desktop (Windows/macOS/Linux): shows native file save dialog
  /// On mobile: uses share sheet
  Future<String?> shareConversation(
    Conversation conversation,
    ExportFormat format,
  ) {
    return _runBound(() async {
      _ref
          .read(engagementAnalyticsServiceProvider)
          .recordFeatureDetached('chat_export');

      final fileName = _sanitizeFileName(conversation.title);
      final messages = await _loadExportMessages(conversation.id);
      _assertCurrentGraph();

      final Uint8List bytes;
      if (format == ExportFormat.pdf) {
        bytes = Uint8List.fromList(await _exportToPdf(conversation, messages));
      } else {
        final content = switch (format) {
          ExportFormat.json => _exportToJson(conversation, messages),
          ExportFormat.markdown => _exportToMarkdown(conversation, messages),
          ExportFormat.plainText => _exportToPlainText(conversation, messages),
          ExportFormat.pdf => throw StateError('Unreachable export format'),
        };
        bytes = Uint8List.fromList(utf8.encode(content));
      }
      _assertCurrentGraph();

      return _publishBytes(
        bytes: bytes,
        fileName: '$fileName.${format.extension}',
        extension: format.extension,
        subject: conversation.title,
      );
    });
  }

  /// Publishes an already-rendered text document. Callers that build their own
  /// content (Hermes transcripts) own the rendering; this seam only knows how
  /// to name, encode and publish bytes.
  Future<String?> shareTextDocument({
    required String content,
    required ExportFormat format,
    required String fileNameSeed,
    required String subject,
  }) {
    return _runBound(() async {
      if (format == ExportFormat.json || format == ExportFormat.pdf) {
        throw UnsupportedError(
          'shareTextDocument publishes plain-text formats only',
        );
      }
      _ref
          .read(engagementAnalyticsServiceProvider)
          .recordFeatureDetached('chat_export');

      final fileName = _sanitizeFileName(fileNameSeed);
      final bytes = Uint8List.fromList(utf8.encode(content));
      _assertCurrentGraph();

      return _publishBytes(
        bytes: bytes,
        fileName: '$fileName.${format.extension}',
        extension: format.extension,
        subject: subject,
      );
    });
  }

  Future<String?> _publishBytes({
    required Uint8List bytes,
    required String fileName,
    required String extension,
    required String subject,
  }) async {
    _assertCurrentGraph();
    if (_platformAdapter.usesSaveDialog) {
      final savedPath = await _platformAdapter.saveFile(
        bytes: bytes,
        fileName: fileName,
        extension: extension,
      );
      try {
        _assertCurrentGraph();
      } on StaleExportOperationException {
        if (savedPath != null) await _deleteFileIfPresent(File(savedPath));
        rethrow;
      }
      return savedPath;
    }

    final directory = await _platformAdapter.cacheDirectory(_identity);
    _assertCurrentGraph();
    final staging = await directory.createTemp('export-');
    final file = File('${staging.path}/$fileName');
    try {
      await file.writeAsBytes(bytes, flush: true);
      _assertCurrentGraph();
      if (bytes.length > 100 * 1024) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        _assertCurrentGraph();
      }
      await _platformAdapter.shareFile(file: file, subject: subject);
      _assertCurrentGraph();
    } catch (error) {
      await _deleteStagingIfPresent(staging);
      rethrow;
    }

    Timer(const Duration(minutes: 5), () {
      runDetachedAction(
        event: LogEvents.storageExportTempCleanupDegraded,
        within: InteractionBudgets.storage,
        action: () => _deleteStagingIfPresent(staging),
      );
    });
    return null;
  }

  Future<void> _deleteStagingIfPresent(Directory directory) async {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
    } on FileSystemException catch (error) {
      AppLogger.instance.event(
        LogEvents.storageExportTempCleanupDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.fileSaveStagingOutcomeUnknown,
          ),
        },
        error: error,
      );
    }
  }

  Future<void> _deleteFileIfPresent(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Cleanup is best-effort and must not replace the export's real result.
    }
  }

  /// Export all conversations
  Future<String> exportAllConversations(ExportFormat format) {
    return _runBound(() async {
      final conversations = _localOnly(
        await _conversationRepository.getAllConversations(),
      );
      _assertCurrentGraph();
      final result = await _exportAllConversations(format, conversations);
      _assertCurrentGraph();
      return result;
    });
  }

  /// Hermes transcripts have their own privacy-safe reader and renderers, so
  /// a bulk dump must never sweep relay-mirrored rows into local-chat output.
  List<Conversation> _localOnly(List<Conversation> conversations) => [
    for (final conversation in conversations)
      if (conversation.kind == ConversationKind.local) conversation,
  ];

  Future<String> _exportAllConversations(
    ExportFormat format,
    List<Conversation> conversations,
  ) async {
    final messagesByConversation = <int, List<Message>>{};
    for (final conversation in conversations) {
      messagesByConversation[conversation.id] = await _loadExportMessages(
        conversation.id,
      );
      _assertCurrentGraph();
    }

    switch (format) {
      case ExportFormat.json:
        return const JsonEncoder.withIndent('  ').convert({
          'exportedAt': DateTime.now().toIso8601String(),
          'conversationCount': conversations.length,
          'conversations': [
            for (final conversation in conversations)
              {
                'conversation': _conversationToMap(conversation),
                'messages': messagesByConversation[conversation.id]!
                    .map(_messageToMap)
                    .toList(),
              },
          ],
        });
      case ExportFormat.markdown:
        final buffer = StringBuffer();
        buffer.writeln('# Exported Conversations');
        buffer.writeln();
        buffer.writeln('Exported at: ${DateTime.now().toIso8601String()}');
        buffer.writeln();
        buffer.writeln('---');
        buffer.writeln();
        for (final conversation in conversations) {
          buffer.writeln(
            _exportToMarkdown(
              conversation,
              messagesByConversation[conversation.id]!,
            ),
          );
          buffer.writeln();
          buffer.writeln('---');
          buffer.writeln();
        }
        return buffer.toString();
      case ExportFormat.plainText:
        final buffer = StringBuffer();
        buffer.writeln('EXPORTED CONVERSATIONS');
        buffer.writeln('='.padRight(50, '='));
        buffer.writeln('Exported at: ${DateTime.now().toIso8601String()}');
        buffer.writeln();
        for (final conversation in conversations) {
          buffer.writeln(
            _exportToPlainText(
              conversation,
              messagesByConversation[conversation.id]!,
            ),
          );
          buffer.writeln();
          buffer.writeln('-'.padRight(50, '-'));
          buffer.writeln();
        }
        return buffer.toString();
      case ExportFormat.pdf:
        throw UnsupportedError('Use shareAllConversationsPdf for PDF export');
    }
  }

  /// Share/save all conversations (platform-aware)
  /// On desktop: shows native file save dialog
  /// On mobile: uses share sheet
  Future<String?> shareAllConversations(ExportFormat format) {
    return _runBound(() async {
      final timestamp = DateTime.now().toIso8601String().split('T')[0];
      final fileName = 'unboundchat_export_$timestamp';
      final conversations = _localOnly(
        await _conversationRepository.getAllConversations(),
      );
      _assertCurrentGraph();

      final Uint8List bytes;
      if (format == ExportFormat.pdf) {
        bytes = Uint8List.fromList(await _exportAllToPdf(conversations));
      } else {
        bytes = Uint8List.fromList(
          utf8.encode(await _exportAllConversations(format, conversations)),
        );
      }
      _assertCurrentGraph();

      return _publishBytes(
        bytes: bytes,
        fileName: '$fileName.${format.extension}',
        extension: format.extension,
        subject: 'UnboundChat Export - $timestamp',
      );
    });
  }

  /// Export all conversations to a single PDF
  Future<List<int>> _exportAllToPdf(List<Conversation> conversations) async {
    final pdf = await _newPdfDocument();
    _assertCurrentGraph();

    final dateFormat = DateFormat('MMM d, yyyy h:mm a');

    for (final conversation in conversations) {
      final messages = await _loadExportMessages(conversation.id);

      // Build flat list of widgets for proper page flow
      final List<pw.Widget> contentWidgets = [];

      // Add header elements separately
      contentWidgets.add(
        pw.Text(
          conversation.title,
          style: _textStyle(fontSize: 18, bold: true),
        ),
      );
      contentWidgets.add(pw.SizedBox(height: 4));
      contentWidgets.add(
        pw.Text(
          'Created: ${dateFormat.format(conversation.createdAt)}${conversation.modelId != null ? " • ${conversation.modelId}" : ""}',
          style: _textStyle(fontSize: 9, color: PdfColors.grey600),
        ),
      );
      contentWidgets.add(pw.SizedBox(height: 8));
      contentWidgets.add(pw.Divider(color: PdfColors.grey400));
      contentWidgets.add(pw.SizedBox(height: 12));

      // Add each message with flat structure
      for (final message in messages) {
        final isUser = message.role.name == 'user';

        contentWidgets.add(
          pw.Container(
            padding: const pw.EdgeInsets.only(bottom: 4),
            child: pw.Text(
              isUser ? 'You' : 'Assistant',
              style: _textStyle(
                fontSize: 10,
                bold: true,
                color: isUser ? PdfColors.blue800 : PdfColors.green800,
              ),
            ),
          ),
        );

        contentWidgets.add(
          pw.Paragraph(
            text: _readableMessage(message, UiPlainTextStyle.plain),
            style: _textStyle(fontSize: 10),
            padding: const pw.EdgeInsets.only(bottom: 8),
          ),
        );

        contentWidgets.add(
          pw.Divider(color: PdfColors.grey300, thickness: 0.5),
        );
        contentWidgets.add(pw.SizedBox(height: 12));
      }

      pdf.addPage(
        pw.MultiPage(
          pageFormat: PdfPageFormat.a4,
          margin: const pw.EdgeInsets.all(48),
          maxPages: 500,
          footer: (context) => pw.Container(
            alignment: pw.Alignment.centerRight,
            margin: const pw.EdgeInsets.only(top: 16),
            child: pw.Text(
              'Page ${context.pageNumber} of ${context.pagesCount}',
              style: _textStyle(fontSize: 8, color: PdfColors.grey500),
            ),
          ),
          build: (context) => contentWidgets,
        ),
      );
    }

    return pdf.save();
  }

  String _exportToJson(Conversation conversation, List<Message> messages) {
    final data = {
      'conversation': _conversationToMap(conversation),
      'messages': messages.map(_messageToMap).toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  String _exportToMarkdown(Conversation conversation, List<Message> messages) {
    final buffer = StringBuffer();
    buffer.writeln('## ${conversation.title}');
    buffer.writeln();
    buffer.writeln('*Created: ${conversation.createdAt.toIso8601String()}*');
    if (conversation.modelId != null) {
      buffer.writeln('*Model: ${conversation.modelId}*');
    }
    buffer.writeln();

    for (final message in messages) {
      final role = message.role.name == 'user' ? 'User' : 'Assistant';
      buffer.writeln('### $role');
      buffer.writeln();
      buffer.writeln(_readableMessage(message, UiPlainTextStyle.markdown));
      buffer.writeln();
    }

    return buffer.toString();
  }

  String _exportToPlainText(Conversation conversation, List<Message> messages) {
    final buffer = StringBuffer();
    buffer.writeln(conversation.title.toUpperCase());
    buffer.writeln('Created: ${conversation.createdAt.toIso8601String()}');
    if (conversation.modelId != null) {
      buffer.writeln('Model: ${conversation.modelId}');
    }
    buffer.writeln();

    for (final message in messages) {
      final role = message.role.name == 'user' ? '[USER]' : '[ASSISTANT]';
      buffer.writeln(role);
      buffer.writeln(_readableMessage(message, UiPlainTextStyle.plain));
      buffer.writeln();
    }

    return buffer.toString();
  }

  Future<List<int>> _exportToPdf(
    Conversation conversation,
    List<Message> messages,
  ) async {
    final pdf = await _newPdfDocument();
    final dateFormat = DateFormat('MMM d, yyyy h:mm a');

    // Build flat list of widgets - each is independently placeable for proper page flow
    final List<pw.Widget> contentWidgets = [];

    // Add header elements separately
    contentWidgets.add(
      pw.Text(conversation.title, style: _textStyle(fontSize: 18, bold: true)),
    );
    contentWidgets.add(pw.SizedBox(height: 4));
    contentWidgets.add(
      pw.Text(
        'Created: ${dateFormat.format(conversation.createdAt)}${conversation.modelId != null ? " • ${conversation.modelId}" : ""}',
        style: _textStyle(fontSize: 9, color: PdfColors.grey600),
      ),
    );
    contentWidgets.add(pw.SizedBox(height: 8));
    contentWidgets.add(pw.Divider(color: PdfColors.grey400));
    contentWidgets.add(pw.SizedBox(height: 12));

    // Add each message - flatten structure so text can flow across pages
    for (final message in messages) {
      final isUser = message.role.name == 'user';

      // Message header (role + time)
      contentWidgets.add(
        pw.Container(
          padding: const pw.EdgeInsets.only(bottom: 4),
          child: pw.Text(
            isUser ? 'You' : 'Assistant',
            style: _textStyle(
              fontSize: 10,
              bold: true,
              color: isUser ? PdfColors.blue800 : PdfColors.green800,
            ),
          ),
        ),
      );

      // Message content - use Paragraph for proper text flow across pages
      contentWidgets.add(
        pw.Paragraph(
          text: _readableMessage(message, UiPlainTextStyle.plain),
          style: _textStyle(fontSize: 10),
          padding: const pw.EdgeInsets.only(bottom: 8),
        ),
      );

      // Divider between messages
      contentWidgets.add(pw.Divider(color: PdfColors.grey300, thickness: 0.5));
      contentWidgets.add(pw.SizedBox(height: 12));
    }

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(48),
        maxPages: 500,
        footer: (context) => pw.Container(
          alignment: pw.Alignment.centerRight,
          margin: const pw.EdgeInsets.only(top: 16),
          child: pw.Text(
            'Page ${context.pageNumber} of ${context.pagesCount}',
            style: _textStyle(fontSize: 8, color: PdfColors.grey500),
          ),
        ),
        build: (context) => contentWidgets,
      ),
    );

    return pdf.save();
  }

  Map<String, dynamic> _conversationToMap(Conversation conversation) {
    return {
      'id': conversation.id,
      'title': conversation.title,
      'modelId': conversation.modelId,
      'providerId': conversation.providerId,
      'isBookmarked': conversation.isBookmarked,
      'createdAt': conversation.createdAt.toIso8601String(),
      'updatedAt': conversation.updatedAt.toIso8601String(),
    };
  }

  Map<String, dynamic> _messageToMap(Message message) {
    return {
      'id': message.id,
      'role': message.role.name,
      'content': message.content,
      'modelId': message.modelId,
      'tokenCount': message.tokenCount,
      'status': message.status.name,
      'createdAt': message.createdAt.toIso8601String(),
    };
  }

  String _sanitizeFileName(String name) {
    final sanitized = name
        .replaceAll(RegExp(r'[<>:"/\\|?*]'), '_')
        .replaceAll(RegExp(r'\s+'), '_')
        .toLowerCase();
    return sanitized.substring(
      0,
      sanitized.length > 50 ? 50 : sanitized.length,
    );
  }
}

/// Provider for export service
final exportServiceProvider = Provider<ExportService>((ref) {
  return ExportService(
    ref: ref,
    identity: ref.watch(localDataIdentityProvider),
    graphGeneration: ref.watch(exportGraphGenerationProvider),
    conversationRepository: ref.watch(conversationRepositoryProvider),
    messageRepository: ref.watch(messageRepositoryProvider),
    agentRunRepository: ref.watch(agentRunRepositoryProvider),
    operationBarrier: ref.watch(localDataExportOperationBarrierProvider),
    platformAdapter: ref.watch(exportPlatformAdapterProvider),
  );
});

String _readableMessage(Message message, UiPlainTextStyle style) =>
    message.role == MessageRole.assistant
    ? uiBlocksToPlainText(message.content, style: style)
    : message.content;
