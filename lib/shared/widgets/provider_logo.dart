// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/config/app_icons.dart';

/// Renders a vendor brand glyph for a given OpenRouter model id.
///
/// Maps a model id like `openai/gpt-4o` or `anthropic/claude-3.5-sonnet`
/// to a bundled SVG under `assets/icons/providers/`. The SVGs are
/// monochrome (`fill="currentColor"`) so they tint with [color] and
/// blend with whatever container we drop them into. Falls back to
/// [AppIcons.bot] when the vendor prefix is unknown — the colour is
/// still respected, so chip styling stays consistent.
///
/// Source: Lobe Icons (https://github.com/lobehub/lobe-icons), MIT.
class ProviderLogo extends StatelessWidget {
  /// Full model id (e.g. `openai/gpt-4o`, `anthropic/claude-3.5-sonnet`,
  /// `google/gemini-2.0-flash`). Null yields the fallback icon.
  final String? modelId;

  /// Render size in logical pixels. The asset is kept square.
  final double size;

  /// Tint applied to both the SVG (`fill: currentColor`) and the fallback
  /// icon. When null, the surrounding [IconTheme] colour is used.
  final Color? color;

  const ProviderLogo({
    super.key,
    required this.modelId,
    this.size = 16,
    this.color,
  });

  /// Resolve a model id to the matching asset filename without extension.
  /// Returns null when no logo is registered for the vendor.
  static String? assetNameFor(String? modelId) {
    if (modelId == null || modelId.isEmpty) return null;
    final id = modelId.toLowerCase();

    // Vendor lookup is keyed off the prefix (the segment before the first
    // slash on OpenRouter), with substring fallbacks for cases where the
    // model id doesn't carry a vendor slug (e.g. raw OpenAI ids like
    // `gpt-4o-mini`). Order matters — more specific matches first.
    final prefix = id.contains('/') ? id.split('/').first : '';

    // Direct prefix matches (OpenRouter convention).
    const prefixMap = <String, String>{
      'openai': 'openai',
      'anthropic': 'anthropic',
      'google': 'google',
      'deepseek': 'deepseek',
      'meta-llama': 'meta',
      'meta': 'meta',
      'mistralai': 'mistral',
      'mistral': 'mistral',
      'x-ai': 'xai',
      'xai': 'xai',
      'grok': 'grok',
      'perplexity': 'perplexity',
      'qwen': 'qwen',
      'alibaba': 'alibaba',
      'cohere': 'cohere',
      'nvidia': 'nvidia',
      'microsoft': 'microsoft',
      'huggingface': 'huggingface',
      'amazon': 'bedrock',
      'aws': 'bedrock',
      'bedrock': 'bedrock',
      'openrouter': 'openrouter',
    };
    final prefixHit = prefixMap[prefix];
    if (prefixHit != null) return prefixHit;

    // Substring fallbacks for vendor-less ids and family names.
    if (id.contains('gpt-') || id.contains('o1-') || id.contains('o3-')) {
      return 'openai';
    }
    if (id.contains('claude')) return 'claude';
    if (id.contains('gemini')) return 'gemini';
    if (id.contains('llama')) return 'meta';
    if (id.contains('grok')) return 'grok';
    if (id.contains('mistral') || id.contains('mixtral')) return 'mistral';
    if (id.contains('qwen')) return 'qwen';
    if (id.contains('deepseek')) return 'deepseek';
    if (id.contains('phi-')) return 'microsoft';
    if (id.contains('copilot')) return 'copilot';

    return null;
  }

  @override
  Widget build(BuildContext context) {
    final asset = assetNameFor(modelId);
    final tint = color ?? IconTheme.of(context).color;
    if (asset == null) {
      return Icon(AppIcons.bot, size: size, color: tint);
    }
    return SvgPicture.asset(
      'assets/icons/providers/$asset.svg',
      width: size,
      height: size,
      colorFilter: tint == null
          ? null
          : ColorFilter.mode(tint, BlendMode.srcIn),
    );
  }
}
