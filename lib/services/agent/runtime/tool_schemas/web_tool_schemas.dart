/// Web tool schemas: web_search and web_extract.
///
/// Ported from Hermes Agent tools/web_tools.py.
library;

/// Native keyless search; server-capable providers retain their server tool.
const Map<String, dynamic> webSearchToolSchema = {
  'name': 'web_search',
  'description':
      'Search using the free anonymous Exa endpoint by default. Returns search metadata, not verified page content. '
      'Explicitly select parallel_mcp for Parallel anonymous search or duckduckgo_lite for DuckDuckGo. '
      'Optionally select the other anonymous provider as fallback_backend: at most one fallback after an eligible failure, sharing the total deadline. '
      'Backend and attempt provenance are returned. After an observed DuckDuckGo failure, explicitly request backend bing_rss for Bing RSS. '
      'No other provider is selected implicitly. Your selected providers receive the query and network origin; anonymous access does not promise zero data retention. The query is passed through to '
      'the configured backend, so operators such as site:domain, '
      'filetype:pdf, intitle:word, -term, and "exact phrase" may work when '
      'the backend supports them.',
  'parameters': {
    'type': 'object',
    'properties': {
      'query': {
        'type': 'string',
        'maxLength': 2000,
        'minLength': 1,
        'description':
            'The search query to look up on the web (at most 2000 characters). You may include '
            'backend-supported operators such as site:example.com, '
            'filetype:pdf, intitle:word, -term, or "exact phrase".',
      },
      'backend': {
        'type': 'string',
        'enum': ['duckduckgo_lite', 'bing_rss', 'exa_mcp', 'parallel_mcp'],
        'default': 'exa_mcp',
        'description':
            'Explicit search provider. Exa is the default. Bing RSS requires an observed DuckDuckGo failure in this run. Exa and Parallel use free anonymous endpoints.',
      },
      'fallback_backend': {
        'type': 'string',
        'enum': ['exa_mcp', 'parallel_mcp'],
        'description':
            'Optional explicit fallback to the other anonymous provider, only when backend is exa_mcp or parallel_mcp. No fallback on Stop, invalid arguments or exhausted deadline; at most two attempts in total.',
      },
      'limit': {
        'type': 'integer',
        'description': 'Maximum number of results to return. Defaults to 5.',
        'minimum': 1,
        'maximum': 10,
        'default': 5,
      },
    },
    'required': ['query'],
  },
};

/// Hermes: tools/web_tools.py `WEB_EXTRACT_SCHEMA`.
///
/// Adapted: PDF text layers use the existing offline reader and owned cache; `char_limit` says the full text is "saved to a file" instead of
/// "stored to disk" — the spill lands in the chat's /chat mount, which the
/// footer names and read_file can page through.
const Map<String, dynamic> webExtractToolSchema = {
  'name': 'web_extract',
  'description':
      'Extract content from web page URLs. Returns clean page content in '
      'markdown/text (no LLM summarization — fast). PDFs up to 8 MiB return '
      'a bounded first text-layer page and a verified local source-cache path. '
      'Use pdf_read with that path and returned source identity for numbered '
      'continuation. Scans may need OCR; mathematical layout can flatten. '
      'PDF failures are explicit; do not claim unread pages were inspected. Pages within '
      'the char budget (default 15000) return whole; larger pages return a '
      "head+tail window with a footer telling you the full text's saved "
      'file path and the read_file call to page through the omitted middle. '
      'Inline images appear as [IMAGE: alt] placeholders; real image URLs '
      'are kept as links. URL identity fields contain scheme, host and path only. '
      'redirected compares normalized full requested and last visited URLs. '
      'A cross-host redirect stops before fetching the target; redirect_url '
      'is an unvisited target needing its own approved read. Follow the recovery hint on failed or timed-out '
      'reads. Error pages do not verify facts.',
  'parameters': {
    'type': 'object',
    'properties': {
      'url': {
        'type': 'string',
        'description': 'Single URL alias. Give exactly one of url or urls.',
      },
      'urls': {
        'type': 'array',
        'items': {'type': 'string'},
        'description':
            'List of URLs to extract content from (max 5 URLs per call). '
            'Give exactly one of url or urls.',
        'maxItems': 5,
      },
      'char_limit': {
        'type': 'integer',
        'description':
            'Optional per-page character budget sent back (default 15000). '
            'Pages larger than this are head+tail truncated with the full '
            'text saved to a file. Raise it when you need more of a long page '
            'inline.',
        'minimum': 2000,
      },
    },
    // No top-level oneOf: Anthropic rejects it in input_schema and fails the
    // whole request. WebExtractToolAdapter enforces exactly one of url/urls.
  },
};
