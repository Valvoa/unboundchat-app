// SPDX-License-Identifier: MIT
// Product facts quoted on the home page, each traced to the app source so a
// future edit knows what to re-check. Keep claims here, not inline in copy.

export const SOURCE_CODE_URL = 'https://github.com/Valvoa/unboundchat-app';

/** OpenRouter's public catalog size, rounded down. Checked 2026-09-24 (458). */
export const OPENROUTER_MODELS = '450+';
export const OPENROUTER_MODELS_CHECKED = 'September 2026';

/** lib/core/database/built_in_prompts.dart */
export const BUILT_IN_PERSONAS = [
  'Assistant',
  'Coder',
  'Writer',
  'Translator',
  'Roleplay',
  'Tutor',
  'Analyst',
  'Brainstorm',
  'Summarizer',
  'Tracker',
  'Concise',
  'Researcher',
  'Coach',
  'Professional',
] as const;

/** lib/services/export/export_service.dart */
export const EXPORT_FORMATS = ['JSON', 'Markdown', 'Plain text', 'PDF'] as const;

/** lib/core/config/accent_presets.dart */
export const ACCENT_PRESETS = [
  { name: 'Deep Navy', color: '#2d5bd9' },
  { name: 'Royal Purple', color: '#8b5cf6' },
  { name: 'Forest', color: '#22a06b' },
  { name: 'Teal', color: '#14b8a6' },
  { name: 'Crimson', color: '#dc2f4f' },
  { name: 'Amber', color: '#e0a030' },
  { name: 'Cyan', color: '#06b6d4' },
  { name: 'Magenta', color: '#c026d3' },
] as const;

/**
 * lib/l10n/app_*.arb — 31 interface locales, English template included.
 * `hello` is a native greeting shown on the language wall.
 */
export const INTERFACE_LANGUAGES = [
  { code: 'ar', name: 'Arabic', hello: 'مرحبا', rtl: true },
  { code: 'cs', name: 'Czech', hello: 'Ahoj' },
  { code: 'da', name: 'Danish', hello: 'Hej' },
  { code: 'de', name: 'German', hello: 'Hallo' },
  { code: 'el', name: 'Greek', hello: 'Γειά σου' },
  { code: 'en', name: 'English', hello: 'Hello' },
  { code: 'es', name: 'Spanish', hello: 'Hola' },
  { code: 'fa', name: 'Persian', hello: 'سلام', rtl: true },
  { code: 'fi', name: 'Finnish', hello: 'Hei' },
  { code: 'fr', name: 'French', hello: 'Bonjour' },
  { code: 'he', name: 'Hebrew', hello: 'שלום', rtl: true },
  { code: 'hi', name: 'Hindi', hello: 'नमस्ते' },
  { code: 'hu', name: 'Hungarian', hello: 'Szia' },
  { code: 'id', name: 'Indonesian', hello: 'Halo' },
  { code: 'it', name: 'Italian', hello: 'Ciao' },
  { code: 'ja', name: 'Japanese', hello: 'こんにちは' },
  { code: 'ko', name: 'Korean', hello: '안녕하세요' },
  { code: 'ms', name: 'Malay', hello: 'Helo' },
  { code: 'nb', name: 'Norwegian Bokmål', hello: 'Hallo' },
  { code: 'nl', name: 'Dutch', hello: 'Hoi' },
  { code: 'pl', name: 'Polish', hello: 'Cześć' },
  { code: 'pt', name: 'Portuguese', hello: 'Olá' },
  { code: 'ro', name: 'Romanian', hello: 'Salut' },
  { code: 'ru', name: 'Russian', hello: 'Привет' },
  { code: 'sv', name: 'Swedish', hello: 'Hej hej' },
  { code: 'th', name: 'Thai', hello: 'สวัสดี' },
  { code: 'tr', name: 'Turkish', hello: 'Merhaba' },
  { code: 'uk', name: 'Ukrainian', hello: 'Привіт' },
  { code: 'vi', name: 'Vietnamese', hello: 'Xin chào' },
  { code: 'zh', name: 'Chinese (Simplified)', hello: '你好' },
  { code: 'zh_TW', name: 'Chinese (Traditional)', hello: '哈囉' },
] as const;
