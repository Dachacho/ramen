#!/usr/bin/env node
// Dev-only runner: copies selected existing e2e specs into blood/e2e/.run,
// swaps in the Blood headless fixture, symlinks Playwright's node_modules, and
// runs the chosen specs. Existing e2e/ files are never modified.
import { cpSync, existsSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, '../..');
const e2eRoot = join(repo, 'e2e');
const runDir = join(here, '.run');
const specsDir = join(runDir, 'specs');
const bin = process.env.BLOOD_E2E_BIN || join(repo, '.tmp/blood/ramen');
const defaultSpecs = [
  'composer-layout.spec.mjs',
  'models.spec.mjs',
  'mentions.spec.mjs',
  'mobile.spec.mjs',
  'new-thread-shortcut.spec.mjs',
  'ramen-look.spec.mjs',
  'sidebar-layout.spec.mjs',
  'sidebar-worktree.spec.mjs',
  'usage-quota.spec.mjs',
];
const specs = process.argv.slice(2).length ? process.argv.slice(2) : defaultSpecs;

if (!existsSync(bin)) {
  console.error(`missing Blood binary at ${bin}; run 'make blood-build' first`);
  process.exit(2);
}
if (!existsSync(join(e2eRoot, 'node_modules/.bin/playwright'))) {
  console.error('missing Playwright; run npm --prefix e2e ci first');
  process.exit(2);
}

rmSync(runDir, { recursive: true, force: true });
mkdirSync(specsDir, { recursive: true });
cpSync(join(here, 'fixtures.mjs'), join(specsDir, 'fixtures.mjs'));
for (const spec of specs) {
  const src = join(e2eRoot, 'tests', spec);
  if (!existsSync(src)) {
    console.error(`unknown spec: ${spec}`);
    process.exit(2);
  }
  cpSync(src, join(specsDir, spec));
}
symlinkSync(join(e2eRoot, 'node_modules'), join(runDir, 'node_modules'), 'dir');
writeFileSync(join(runDir, 'playwright.config.mjs'), `
import { defineConfig, devices } from '@playwright/test';
export default defineConfig({
  testDir: './specs',
  fullyParallel: true,
  workers: process.env.CI ? 4 : 2,
  retries: 0,
  timeout: 30_000,
  expect: { timeout: 7_500 },
  reporter: 'line',
  use: { headless: true, trace: 'retain-on-failure', screenshot: 'only-on-failure', video: 'off' },
  projects: [{ name: 'chromium', use: { ...devices['Desktop Chrome'] } }],
});
`);

const res = spawnSync(join(e2eRoot, 'node_modules/.bin/playwright'), [
  'test', '--config', join(runDir, 'playwright.config.mjs'),
], { cwd: runDir, stdio: 'inherit', env: { ...process.env, BLOOD_E2E_REPO: repo, BLOOD_E2E_BIN: bin } });

rmSync(runDir, { recursive: true, force: true });
process.exit(res.status ?? 1);
