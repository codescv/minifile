#!/usr/bin/env node
/**
 * Bumps the MiniFile semver version and native build number (Android versionCode /
 * iOS CURRENT_PROJECT_VERSION) in lockstep across the monorepo.
 *
 * Version code convention: `major * 10000 + minor * 100 + patch` (with monotonic +1 fallback).
 *
 * Usage:
 *   node scripts/bump-version.mjs [explicitSemver]
 */
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = resolve(dirname(fileURLToPath(import.meta.url)), '..');

function parseSemver(version) {
  const parts = version.trim().split('.').map(Number);
  if (parts.length !== 3 || parts.some((n) => !Number.isInteger(n) || n < 0)) {
    throw new Error(`Invalid semver version: ${version}`);
  }
  return parts;
}

function bumpPatch(version) {
  const [maj, min, pat] = parseSemver(version);
  return `${maj}.${min}.${pat + 1}`;
}

const rootPkgPath = resolve(rootDir, 'package.json');
const rootPkg = JSON.parse(readFileSync(rootPkgPath, 'utf8'));
const oldVersion = rootPkg.version;
const explicitVersion = process.argv[2];
const nextVersion =
  explicitVersion && !explicitVersion.startsWith('-') ? explicitVersion : bumpPatch(oldVersion);
const [maj, min, pat] = parseSemver(nextVersion);
const semverBuildCode = maj * 10000 + min * 100 + pat;

const pkgPaths = [
  'package.json',
  'packages/platform/package.json',
  'packages/ui/package.json',
  'packages/host-android/package.json',
  'packages/host-ios/package.json',
];

for (const rel of pkgPaths) {
  const full = resolve(rootDir, rel);
  if (!existsSync(full)) continue;
  const pkg = JSON.parse(readFileSync(full, 'utf8'));
  pkg.version = nextVersion;
  writeFileSync(full, `${JSON.stringify(pkg, null, 2)}\n`, 'utf8');
}

let nextVersionCode = semverBuildCode;
const gradlePath = resolve(rootDir, 'packages/host-android/android/app/build.gradle');
if (existsSync(gradlePath)) {
  const gradle = readFileSync(gradlePath, 'utf8');
  const updatedGradle = gradle
    .replace(/versionCode\s+(\d+)/, (_m, code) => {
      nextVersionCode = Math.max(Number(code) + 1, semverBuildCode);
      return `versionCode ${nextVersionCode}`;
    })
    .replace(/versionName\s+"[^"]+"/, `versionName "${nextVersion}"`);
  writeFileSync(gradlePath, updatedGradle, 'utf8');
}

const iosXcconfigPath = resolve(rootDir, 'packages/host-ios/Config/MiniFile.xcconfig');
if (existsSync(iosXcconfigPath)) {
  const iosXcconfig = readFileSync(iosXcconfigPath, 'utf8');
  const updatedIosXcconfig = iosXcconfig
    .replace(/^MARKETING_VERSION\s*=\s*.*$/m, `MARKETING_VERSION = ${nextVersion}`)
    .replace(/^CURRENT_PROJECT_VERSION\s*=\s*.*$/m, `CURRENT_PROJECT_VERSION = ${nextVersionCode}`);
  writeFileSync(iosXcconfigPath, updatedIosXcconfig, 'utf8');
}

console.log(
  `[bump-version] ${oldVersion} -> ${nextVersion} (Android versionCode / iOS build ${nextVersionCode})`,
);
