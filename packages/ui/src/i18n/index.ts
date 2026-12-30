import type { ResolvedAppLanguage } from '@minifile/platform';
import { EN_STRINGS } from './en.js';
import { JA_STRINGS } from './ja.js';
import type { I18nKey, I18nTable } from './keys.js';
import { ZH_STRINGS } from './zh.js';

export { I18N_KEYS, type I18nKey, type I18nTable } from './keys.js';
export { EN_STRINGS } from './en.js';
export { ZH_STRINGS } from './zh.js';
export { JA_STRINGS } from './ja.js';

const TABLES: Record<ResolvedAppLanguage, I18nTable> = {
  en: EN_STRINGS,
  zh: ZH_STRINGS,
  ja: JA_STRINGS,
};

export const NATIVE_LANGUAGE_NAME: Record<ResolvedAppLanguage, string> = {
  en: 'English',
  zh: '中文',
  ja: '日本語',
};

export function getI18nTable(lang: ResolvedAppLanguage): I18nTable {
  return TABLES[lang] ?? EN_STRINGS;
}

export function translate(
  lang: ResolvedAppLanguage,
  key: I18nKey,
  ...args: Array<string | number>
): string {
  let text = getI18nTable(lang)[key];
  for (let i = 0; i < args.length; i++) {
    text = text.replaceAll(`{${i}}`, String(args[i]));
  }
  return text;
}
