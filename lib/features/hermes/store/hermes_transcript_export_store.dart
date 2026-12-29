// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../hermes_prompt.dart';
import '../hermes_transcript_export.dart';
import 'hermes_store_context.dart';
import 'src/hermes_store_projections.dart';

final class HermesTranscriptExportStore {
  HermesTranscriptExportStore(this._context);

  final HermesStoreContext _context;

  /// Projects one Hermes conversation into the on-screen facts only. The
  /// query deliberately reads nothing but the columns the chat renders, so a
  /// later edit cannot widen an export into relay or file-vault territory.
  Future<HermesTranscript> readTranscript(int conversationId) async {
    final conversation = await _context.requireHermesConversation(
      conversationId,
    );
    final messages = _context.db.messages;
    final bindings = _context.db.hermesMessageBindings;
    final channels = _context.db.hermesChannelBindings;
    final promptStates = _context.db.hermesMessagePromptStates;
    final links = _context.db.hermesMessageMedia;
    final assets = _context.db.hermesMediaAssets;
    final query =
        _context.db.select(messages).join([
            innerJoin(bindings, bindings.localMessageId.equalsExp(messages.id)),
            innerJoin(
              channels,
              channels.id.equalsExp(bindings.channelBindingId),
            ),
            leftOuterJoin(
              promptStates,
              promptStates.messageBindingId.equalsExp(bindings.id),
            ),
            leftOuterJoin(links, links.messageBindingId.equalsExp(bindings.id)),
            leftOuterJoin(
              assets,
              assets.assetId.equalsExp(links.assetId) &
                  assets.generation.equalsExp(links.assetGeneration),
            ),
          ])
          ..where(
            messages.conversationId.equals(conversationId) &
                messages.isDeleted.equals(false) &
                channels.conversationId.equals(conversationId),
          )
          // Identical to the on-screen ordering; media links descend by id so
          // the chat's "newest link wins" choice is the first candidate.
          ..orderBy([
            ...hermesTranscriptOrder(
              messages,
              bindings,
              mode: OrderingMode.asc,
            ),
            OrderingTerm.desc(links.id),
          ]);

    final rows = await query.get();
    final entries = <HermesTranscriptEntry>[];
    var index = 0;
    while (index < rows.length) {
      final message = rows[index].readTable(messages);
      final relayCreatedAtMs = rows[index].readTable(bindings).relayCreatedAtMs;
      final prompt = rows[index].readTableOrNull(promptStates);
      final candidates = <HermesMediaAsset?>[];
      var hasMediaLink = false;
      while (index < rows.length &&
          rows[index].readTable(messages).id == message.id) {
        final row = rows[index];
        if (row.readTableOrNull(links) != null) {
          hasMediaLink = true;
          candidates.add(row.readTableOrNull(assets));
        }
        index++;
      }
      entries.add(
        HermesTranscriptEntry(
          sender: message.role == MessageRole.user
              ? HermesTranscriptSender.you
              : HermesTranscriptSender.hermes,
          at: relayCreatedAtMs == null
              ? message.createdAt.toUtc()
              : DateTime.fromMillisecondsSinceEpoch(
                  relayCreatedAtMs,
                  isUtc: true,
                ),
          body: _transcriptBody(
            message: message,
            prompt: prompt == null ? null : promptFromRow(prompt),
            media: hasMediaLink ? _chosenTranscriptAsset(candidates) : null,
            hasMediaLink: hasMediaLink,
          ),
        ),
      );
    }
    return HermesTranscript(title: conversation.title, entries: entries);
  }

  /// Matches the chat's pick: the first ready asset, otherwise the first row.
  HermesMediaAsset? _chosenTranscriptAsset(List<HermesMediaAsset?> candidates) {
    for (final candidate in candidates) {
      if (candidate?.state == HermesMediaAssetState.ready) return candidate;
    }
    return candidates.isEmpty ? null : candidates.first;
  }

  String _transcriptBody({
    required Message message,
    required HermesPrompt? prompt,
    required HermesMediaAsset? media,
    required bool hasMediaLink,
  }) {
    if (prompt != null) {
      // The chat renders a prompt as its body alone, so the stored message
      // content never reaches the transcript. Only a confirmed selection is
      // an answer; a pending attempt is not.
      final selected = prompt.selectedOptionId;
      final answer = selected == null
          ? null
          : prompt.options
                .where((option) => option.id == selected)
                .firstOrNull
                ?.label;
      return '${prompt.body} → ${answer ?? '(no answer)'}';
    }
    if (hasMediaLink) {
      final placeholder = _transcriptMediaPlaceholder(media);
      final caption = message.content.trim();
      return caption.isEmpty ? placeholder : '$placeholder\n$caption';
    }
    return message.content;
  }

  /// Only the kind and the display name may surface; never a local name,
  /// digest, size, mime type or asset identity.
  String _transcriptMediaPlaceholder(HermesMediaAsset? media) {
    if (media == null) return '[file]';
    return switch (media.kind) {
      HermesMediaKind.image => '[image: ${media.displayName}]',
      HermesMediaKind.video ||
      HermesMediaKind.document => '[file: ${media.displayName}]',
      HermesMediaKind.audio || HermesMediaKind.voice => '[audio]',
    };
  }
}
