import { expect, type Page } from '@playwright/test';

export interface PageAuditGuard {
  assertClean: () => void;
}

/**
 * Attaches global console error, uncaught pageerror, and CSP `securitypolicyviolation`
 * listeners to every E2E page so ZERO console errors and ZERO CSP violations are enforced.
 */
export async function attachStrictSecurityAudit(page: Page): Promise<PageAuditGuard> {
  const consoleErrors: string[] = [];
  const pageErrors: string[] = [];
  const cspViolations: string[] = [];

  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      consoleErrors.push(msg.text());
    }
  });
  page.on('pageerror', (err) => {
    pageErrors.push(err.message);
  });

  await page.addInitScript(() => {
    (window as unknown as { __cspViolations: string[] }).__cspViolations = [];
    document.addEventListener('securitypolicyviolation', (ev) => {
      (window as unknown as { __cspViolations: string[] }).__cspViolations.push(
        `${ev.violatedDirective} (${ev.blockedURI || 'inline'})`,
      );
    });
  });

  return {
    assertClean: () => {
      expect(consoleErrors, 'Expected zero console.error messages').toEqual([]);
      expect(pageErrors, 'Expected zero uncaught pageerror exceptions').toEqual([]);
      expect(cspViolations, 'Expected zero CSP violations').toEqual([]);
    },
  };
}

export async function assertZeroCspViolations(page: Page): Promise<void> {
  const violations = await page.evaluate(
    () => (window as unknown as { __cspViolations?: string[] }).__cspViolations ?? [],
  );
  expect(violations, 'Expected zero securitypolicyviolation events').toEqual([]);
}
