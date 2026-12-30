import { readdirSync, readFileSync, statSync } from 'node:fs';
import { extname, join, relative, resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { EN_STRINGS, I18N_KEYS, JA_STRINGS, ZH_STRINGS } from './i18n/index.js';

const REPO_ROOT = resolve(import.meta.dirname, '../../..');

function collectSourceFiles(dirs: readonly string[]): string[] {
  const out: string[] = [];
  const walk = (dir: string) => {
    for (const name of readdirSync(dir)) {
      if (name === 'node_modules' || name === 'dist' || name === 'www') continue;
      const full = join(dir, name);
      const st = statSync(full);
      if (st.isDirectory()) {
        walk(full);
      } else if (st.isFile()) {
        const ext = extname(name);
        if (['.ts', '.tsx', '.html', '.css'].includes(ext) && !name.includes('.test.')) {
          out.push(full);
        }
      }
    }
  };
  for (const d of dirs) walk(resolve(REPO_ROOT, d));
  return out;
}

describe('Security hardening, zero-emoji policy, and i18n parity', () => {
  const webSourceFiles = collectSourceFiles([
    'packages/ui/src',
    'packages/platform/src',
    'packages/host-android/web',
  ]);

  it('bans dangerous DOM/code injection sinks across all web source files', () => {
    const forbidden: ReadonlyArray<{ name: string; regex: RegExp }> = [
      { name: 'innerHTML', regex: /\binnerHTML\b/ },
      { name: 'outerHTML', regex: /\bouterHTML\b/ },
      { name: 'dangerouslySetInnerHTML', regex: /\bdangerouslySetInnerHTML\b/ },
      { name: 'document.write', regex: /\bdocument\.write\s*\(/ },
      { name: 'eval()', regex: /\beval\s*\(/ },
      { name: 'new Function()', regex: /\bnew\s+Function\s*\(/ },
      { name: 'setAttribute("style", ...)', regex: /setAttribute\s*\(\s*['"]style['"]/ },
    ];

    const violations: string[] = [];
    for (const file of webSourceFiles) {
      const content = readFileSync(file, 'utf8');
      for (const rule of forbidden) {
        if (rule.regex.test(content)) {
          violations.push(`${relative(REPO_ROOT, file)}: forbidden ${rule.name}`);
        }
      }
    }
    expect(violations).toEqual([]);
  });

  it('bans localStorage / sessionStorage / indexedDB persistence in web runtime', () => {
    const storageRe = /\b(localStorage|sessionStorage|indexedDB)\b/;
    const violations: string[] = [];
    for (const file of webSourceFiles) {
      const content = readFileSync(file, 'utf8');
      if (storageRe.test(content)) {
        violations.push(relative(REPO_ROOT, file));
      }
    }
    expect(violations).toEqual([]);
  });

  it('enforces zero Unicode emojis across all UI components, screens, CSS, and i18n tables', () => {
    const emojiRe = /\p{Extended_Pictographic}/u;
    const uiFiles = collectSourceFiles(['packages/ui/src']);
    const violations: string[] = [];

    for (const file of uiFiles) {
      const content = readFileSync(file, 'utf8');
      const match = content.match(emojiRe);
      if (match) {
        violations.push(`${relative(REPO_ROOT, file)}: found emoji "${match[0]}"`);
      }
    }
    expect(violations).toEqual([]);
  });

  it('enforces 100% key and placeholder parity across en, zh, and ja i18n tables', () => {
    const tables = [
      { lang: 'en', table: EN_STRINGS },
      { lang: 'zh', table: ZH_STRINGS },
      { lang: 'ja', table: JA_STRINGS },
    ] as const;

    const sortedKeys = [...I18N_KEYS].sort();
    for (const { lang, table } of tables) {
      expect(Object.keys(table).sort(), `${lang} keys mismatch`).toEqual(sortedKeys);
      for (const key of I18N_KEYS) {
        const val = table[key];
        expect(typeof val).toBe('string');
        expect(val.trim().length, `${lang}.${key} is empty`).toBeGreaterThan(0);
      }
    }

    // Verify placeholder parity ({0}, {1}, {2}) across en/zh/ja
    const placeholders = (s: string) => [...new Set(s.match(/\{\d+\}/g) ?? [])].sort();
    for (const key of I18N_KEYS) {
      const enPh = placeholders(EN_STRINGS[key]);
      expect(placeholders(ZH_STRINGS[key]), `zh.${key} placeholder mismatch`).toEqual(enPh);
      expect(placeholders(JA_STRINGS[key]), `ja.${key} placeholder mismatch`).toEqual(enPh);
    }
  });

  it('enforces strict style-src self CSP (zero unsafe-inline / static style attrs) in HTML entrypoints', () => {
    for (const rel of ['packages/host-android/web/index.html', 'packages/ui/dev/index.html']) {
      const html = readFileSync(resolve(REPO_ROOT, rel), 'utf8');
      expect(html).toContain("style-src 'self'");
      expect(html).toContain("script-src 'self'");
      expect(html).not.toContain('unsafe-inline');
      expect(html).not.toContain('unsafe-eval');
      expect(html).not.toMatch(/\sstyle\s*=/i);
    }
  });

  it('enforces --prerelease isolation on scripts/release-ota.mjs', () => {
    const script = readFileSync(resolve(REPO_ROOT, 'scripts/release-ota.mjs'), 'utf8');
    expect(script).toContain("DEFAULT_REPO = 'codescv/minifile'");
    expect(script).toContain("DEFAULT_TAG = 'ota-latest'");
    expect(script).toContain("'--prerelease'");
  });
});
