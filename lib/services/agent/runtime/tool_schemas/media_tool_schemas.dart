/// Media tool schemas: vision_analyze, image_generate and text_to_speech.
///
/// Ported from Hermes Agent tools/vision_tools.py,
/// tools/image_generation_tool.py and tools/tts_tool.py.
library;

/// Hermes: tools/vision_tools.py `VISION_ANALYZE_SCHEMA`.
///
/// Adapted: `image_url` names workspace paths (/chat/...) instead of a
/// "local file path", since the model has no view of the device filesystem.
const Map<String, dynamic> visionAnalyzeToolSchema = {
  'name': 'vision_analyze',
  'description':
      'Load an image into the conversation so you can see it. Call it any '
      'time the user references an image — then answer from what you see.',
  'parameters': {
    'type': 'object',
    'properties': {
      'path': {
        'type': 'string',
        'description':
            'Workspace image path (/chat/... or /project/...). Give exactly '
            'one of path or image_url.',
      },
      'image_url': {
        'type': 'string',
        'description':
            'Image URL (http/https), workspace file path (/chat/...), or '
            'data: URL to load. Give exactly one of path or image_url.',
      },
      'question': {
        'type': 'string',
        'description': 'Your question or request about the image.',
      },
      'region': {
        'type': 'array',
        'items': {'type': 'integer'},
        'minItems': 4,
        'maxItems': 4,
        'description':
            'Optional [x1, y1, x2, y2] crop in ORIGINAL-image pixel '
            'coordinates, applied before any downscaling — the crop keeps '
            'full resolution. Load the full image first, then re-call with a '
            'region to zoom into small text or fine detail.',
      },
    },
    'required': ['question'],
    // No top-level oneOf: Anthropic rejects it in input_schema and fails the
    // whole request. VisionToolAdapter enforces exactly one of path/image_url.
  },
};

/// Hermes: tools/image_generation_catalog.py `VALID_ASPECT_RATIOS`.
const List<String> imageAspectRatios = ['landscape', 'square', 'portrait'];

/// Hermes: tools/image_generation_tool.py `_build_dynamic_image_schema`.
///
/// Rendered from the active image model's capabilities: edit inputs and
/// upscaling are advertised only when the model supports them.
///
/// Adapted: `image_url` and reference images name workspace paths instead
/// of "an absolute local file path from the conversation".
Map<String, dynamic> buildImageGenerateSchema({
  bool canEdit = false,
  int maxReferenceImages = 0,
  bool supportsUpscale = false,
}) {
  final editClause = canEdit
      ? ', or edit / transform an existing image by passing image_url'
      : ' (text-to-image only — the active model cannot edit existing '
            'images)';
  final properties = <String, dynamic>{
    'prompt': {
      'type': 'string',
      'description':
          'The text prompt describing the desired image (text-to-image) or '
          'the edit to apply (image-to-image). Be detailed and descriptive.',
    },
    'aspect_ratio': {
      'type': 'string',
      'enum': imageAspectRatios,
      'description':
          "The aspect ratio of the generated image. 'landscape' is 16:9 "
          "wide, 'portrait' is 16:9 tall, 'square' is 1:1.",
      'default': 'landscape',
    },
    if (canEdit)
      'image_url': {
        'type': 'string',
        'description':
            'Source image to edit/transform (image-to-image). A public URL '
            'or a workspace file path (/chat/...) from the conversation. '
            'Omit for text-to-image.',
      },
    if (canEdit && maxReferenceImages > 1)
      'reference_image_urls': {
        'type': 'array',
        'items': {'type': 'string'},
        'maxItems': maxReferenceImages,
        'description':
            'Up to $maxReferenceImages additional reference images (style, '
            'character, or composition) guiding an edit. URLs or workspace '
            'file paths.',
      },
    if (supportsUpscale)
      'upscale': {
        'type': 'boolean',
        'description':
            'Post-generation high-resolution pass (~2x, extra cost/latency), '
            'off by default. A creative enhancer that can alter fine detail '
            '(rendered text, faces) — use only when resolution matters more '
            'than fidelity.',
      },
  };
  return {
    'name': 'image_generate',
    'description':
        'Generate high-quality images from text prompts$editClause. Returns '
        'the result in the `image` field — a URL or an absolute file path; '
        "reference it in your response using the current platform's "
        'file-delivery convention.',
    'parameters': {
      'type': 'object',
      'properties': properties,
      'required': ['prompt'],
    },
  };
}

/// Hermes: tools/tts_tool.py `TTS_SCHEMA`.
///
/// Adapted: the description drops `MEDIA:` delivery, Telegram voice
/// bubbles, CLI `~/voice-memos/` and `tts.providers` — the audio file lands
/// in /chat and shows as a playable card; `output_path` defaults under /chat
/// instead of HERMES_HOME; `provider` and `speed` are dropped because voice
/// and provider are user settings here; the per-provider character caps are
/// not promised.
const Map<String, dynamic> textToSpeechToolSchema = {
  'name': 'text_to_speech',
  'description':
      'Convert text to speech audio. The audio file is saved under /chat and '
      'appears in the chat as a playable file card. Voice and provider are '
      'user-configured, not model-selected.',
  'parameters': {
    'type': 'object',
    'properties': {
      'text': {
        'type': 'string',
        'description': 'The text to convert to speech.',
      },
      'output_path': {
        'type': 'string',
        'description':
            'Optional custom file path to save the audio (/chat/... or '
            '/home/...). Defaults to a new file under /chat.',
      },
      'instructions': {
        'type': 'string',
        'description':
            'Optional voice-design guidance: tone, emotion, pacing, accent, '
            "whispering, impressions (e.g. 'Speak in a cheerful, excited "
            "whisper'). Silently ignored by voices that don't support it.",
      },
    },
    'required': ['text'],
  },
};
