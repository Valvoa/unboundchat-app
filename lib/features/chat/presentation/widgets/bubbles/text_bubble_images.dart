// SPDX-License-Identifier: MIT
part of 'text_bubble.dart';

/// Generated images inside rich Markdown, and the rich-only inline constructs
/// that keep a segment off the inline-only renderer.
extension _TextBubbleRichInline on TextBubble {
  /// The answer with links to the app's generated images turned into those
  /// images. Only full chat bubbles own a workspace to show them from.
  String _inlineGeneratedImages(String markdown) =>
      message == null || richContentPolicy != MessageTextRichContentPolicy.full
      ? markdown
      : inlineGeneratedWorkspaceImages(markdown);

  /// Whether [segment] needs the rich renderer although it has no block
  /// syntax: the inline-only renderer prints character references raw and
  /// citation markers as plain text.
  bool _needsRichInline(String segment) =>
      hasHtmlCharacterReference(segment) ||
      hasResolvableCitationMarker(
        segment,
        _citationSourcesOf(_effectiveContent),
      );

  /// The inline image for a generated-image destination, or null when
  /// [imageUrl] is anything else and the ordinary image branches apply.
  Widget? _generatedImage(
    BuildContext context,
    WidgetRef ref,
    String imageUrl, {
    required String markdown,
    required _MarkdownTapTargets? tapTargets,
    required bool optOutOfSelection,
  }) {
    final original = message;
    final generated = original == null
        ? null
        : generatedWorkspaceImagePath(imageUrl);
    if (original == null || generated == null) return null;
    final image = GeneratedWorkspaceImage(
      file: WorkspaceLocation.chat(original.conversationId, generated),
      label:
          generatedWorkspaceImageLabel(markdown, imageUrl) ??
          AppLocalizations.of(context)!.generatedImage,
      onOpen: () => _openLinkHandled(context, ref, imageUrl),
      handlesTap: tapTargets == null,
    );
    if (tapTargets != null) {
      return _MarkdownTapTarget(
        targets: tapTargets,
        url: imageUrl,
        child: image,
      );
    }
    return optOutOfSelection
        ? SelectionContainer.disabled(child: image)
        : image;
  }
}

/// Citation destinations per message text, so a rebuild does not rescan it.
final _citationSourceCache = <String, Map<int, String>>{};

Map<int, String> _citationSourcesOf(String content) {
  final cached = _citationSourceCache[content];
  if (cached != null) return cached;
  if (_citationSourceCache.length >= 64) _citationSourceCache.clear();
  return _citationSourceCache[content] = markdownCitationSources(content);
}

class _TextOnlyImagePlaceholder extends StatelessWidget {
  const _TextOnlyImagePlaceholder();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      image: true,
      label: l10n.agentImageNotShown(AgentIdentityScope.nameOf(context)),
      excludeSemantics: true,
      child: Container(
        key: const ValueKey('hermes-rich-image-placeholder'),
        width: double.infinity,
        padding: const EdgeInsets.all(AppSpacing.l),
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: AppRadius.rM,
          border: Border.all(color: context.chroma.borderSubtle),
        ),
        child: Row(
          children: [
            Icon(
              AppIcons.imageNotSupported,
              color: context.chroma.textTertiary,
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Text(
                l10n.agentImageNotShown(AgentIdentityScope.nameOf(context)),
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
