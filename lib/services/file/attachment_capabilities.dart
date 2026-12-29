// SPDX-License-Identifier: MIT
import '../../features/models/data/repositories/model_repository.dart';
import 'file_picker_service.dart';

/// Centralized rules for which attachment types each model/provider
/// can process. Single source of truth for file type filtering.
class AttachmentCapabilities {
  AttachmentCapabilities._();

  /// Most images one request sends to the model, so the most photos the
  /// composer accepts for one message. The photo-limit copy names this number.
  static const int maxImagesPerMessage = 4;

  /// Text-based extensions that can be read as UTF-8 and inlined
  /// into message content for any model.  Matches the full set of
  /// text formats supported by OpenRouter.
  static const Set<String> textBasedExtensions = {
    // Documents
    'txt', 'md', 'rst', 'adoc', 'asciidoc',
    'tex', 'latex', 'bib', 'log',
    // Data formats
    'csv', 'json', 'xml', 'rdf', 'rss', 'ics',
    // Config
    'yaml', 'yml', 'toml', 'ini', 'cfg',
    'conf', 'properties', 'env',
    // Web & styling
    'html', 'htm', 'xhtml', 'shtml',
    'css', 'scss', 'sass', 'less', 'styl',
    // JavaScript / frameworks
    'js', 'mjs', 'cjs',
    'vue', 'svelte', 'astro',
    'hbs', 'mustache', 'ejs', 'pug',
    // C / C++
    'c', 'h', 'cpp', 'cc', 'cxx',
    'hpp', 'hh', 'hxx',
    // General-purpose languages
    'java', 'py', 'go', 'rs',
    'm', 'mm', 'swift', 'zig',
    'kt', 'kts', 'scala', 'sc',
    'groovy', 'rb', 'ru',
    // Functional / niche languages
    'clj', 'cljs', 'cljc', 'edn',
    'hs', 'lhs', 'elm',
    'ml', 'mli',
    'fs', 'fsi', 'fsx', 'fsscript',
    'erl', 'hrl', 'ex', 'exs',
    // Other languages
    'cr', 'pl', 'pm', 't', 'pod',
    'tcl', 'pas', 'pp',
    'd', 'nim', 'coffee', 'dart',
    'r', 'jl', 'lua',
    // Hardware / math
    'v', 'vhd', 'vhdl', 'mat', 'ipynb',
    // Shell / scripts
    'sh', 'bash', 'zsh', 'fish',
    'bat', 'cmd', 'ps1', 'psm1', 'psd1',
    // Build / devops
    'dockerfile', 'makefile', 'cmake',
    'bazel', 'bzl',
    // Version control / IDE
    'gitignore', 'gitattributes', 'gitmodules',
    'editorconfig', 'dockerignore',
    // Database / API
    'sql', 'graphql', 'gql',
    'proto', 'thrift', 'avsc', 'avdl',
    // Shaders / graphics
    'glsl', 'vert', 'frag', 'shader',
    'hlsl', 'metal',
    // Assembly
    'asm', 's', 'nasm',
  };

  /// Extensions that require client-side conversion to text
  /// before sending (.docx can be parsed via docx_to_text).
  static const Set<String> convertibleDocExtensions = {'docx'};

  /// All document extensions the app supports.
  static final Set<String> allDocumentExtensions = {
    'pdf',
    ...convertibleDocExtensions,
    ...textBasedExtensions,
  };

  /// Returns the set of allowed document extensions for the given
  /// model. Returns all extensions when no model is selected (don't
  /// restrict before model is chosen).
  static Set<String> allowedDocumentExtensions(UnifiedModel? model) {
    if (model == null) return allDocumentExtensions;

    switch (model.provider) {
      case ApiProviderType.openRouter:
        // OpenRouter supports PDF as file parts + all text formats.
        // Binary doc/docx are rejected by OpenRouter, but .docx
        // can be converted to text client-side and inlined.
        return {'pdf', ...convertibleDocExtensions, ...textBasedExtensions};

      case ApiProviderType.google:
        // Google Gemini supports PDF natively + text formats.
        // .docx converted client-side.
        if (model.supportsFiles) {
          return {'pdf', ...convertibleDocExtensions, ...textBasedExtensions};
        }
        return {...convertibleDocExtensions, ...textBasedExtensions};

      case ApiProviderType.openAi:
      case ApiProviderType.chatGpt:
        // OpenAI direct doesn't support inline base64 files.
        // Text files + .docx (converted) can be inlined.
        return {...convertibleDocExtensions, ...textBasedExtensions};

      case ApiProviderType.selfHosted:
        // Conservative — text files + .docx (converted) inlined.
        return {...convertibleDocExtensions, ...textBasedExtensions};
    }
  }

  /// Whether image attachments are supported by the model.
  static bool supportsImages(UnifiedModel? model) {
    if (model == null) return true;
    return model.supportsVision;
  }

  /// Whether any document attachment type is possible.
  static bool supportsAnyDocuments(UnifiedModel? model) {
    return allowedDocumentExtensions(model).isNotEmpty;
  }

  /// Check if a specific attachment is compatible with the model.
  static bool isAttachmentCompatible(
    PickedAttachment attachment,
    UnifiedModel? model,
  ) {
    if (model == null) return true;

    if (attachment.isImage) {
      return supportsImages(model);
    }

    if (attachment.isDocument) {
      final ext = _extensionOf(attachment.name);
      return allowedDocumentExtensions(model).contains(ext);
    }

    // Audio attachments — always allowed (handled separately)
    return true;
  }

  /// Whether a document attachment should be inlined as text
  /// rather than sent as a binary FileAttachment.
  ///
  /// Returns true for text-based files and .docx (which is
  /// converted to text client-side) on models without native
  /// file support.
  static bool shouldInlineAsText(
    PickedAttachment attachment,
    UnifiedModel model,
  ) {
    if (!attachment.isDocument) return false;
    final ext = _extensionOf(attachment.name);

    // .docx is always inlined (converted to text client-side)
    // because no provider supports raw .docx as a file part.
    if (convertibleDocExtensions.contains(ext)) return true;

    if (!textBasedExtensions.contains(ext)) return false;

    // Direct OpenAI and self-hosted chat-completion adapters do not expose a
    // portable binary-file part, even if discovery says the model has files.
    if (model.provider == ApiProviderType.openAi ||
        model.provider == ApiProviderType.selfHosted) {
      return true;
    }

    // If the routed model has native file support, send as binary.
    if (model.supportsFiles) return false;

    // OpenRouter PDFs are auto-parsed, so PDF should not be
    // inlined (handled as FileAttachment)
    if (ext == 'pdf') return false;

    return true;
  }

  /// Human-readable label of supported document types for the
  /// given model, suitable for UI display.
  static String supportedDocTypesLabel(UnifiedModel? model) {
    final exts = allowedDocumentExtensions(model);
    // Show a compact label — just the key document types,
    // not the full 100+ extension list.
    const keyTypes = [
      'PDF',
      'DOCX',
      'TXT',
      'CSV',
      'JSON',
      'XML',
      'MD',
      'YAML',
      'HTML',
      'PY',
      'JS',
      'SQL',
    ];
    final available = keyTypes
        .where((t) => exts.contains(t.toLowerCase()))
        .toList();
    if (available.length < exts.length) {
      return '${available.join(', ')} + more';
    }
    return available.join(', ');
  }

  static String _extensionOf(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot == -1 || dot == fileName.length - 1) return '';
    return fileName.substring(dot + 1).toLowerCase();
  }
}
