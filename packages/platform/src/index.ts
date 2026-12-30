/**
 * @minifile/platform public entrypoint.
 *
 * Phase 0 freezes:
 * - `./contracts.js`
 * - `./capabilities.js`
 * - `./ota-pubkey.js`
 * - `./stream-urls.js`
 *
 * Phase 1 (`coder-web`) adds exports for `qr-svg`, `formatters`, `capacitor/*`, and `mock/*`.
 */

export * from './contracts.js';
export * from './capabilities.js';
export * from './ota-pubkey.js';
export * from './stream-urls.js';
