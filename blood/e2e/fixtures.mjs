// Dev-only Playwright fixture for exercising the Blood headless backend.
// Adapted from e2e/tests/fixtures.mjs: spawns the real Blood binary with
// --headless and --static-root instead of the Go e2e-server fixture.
import { test as base, expect } from '@playwright/test';
import { execFileSync, spawn } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';

const here = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = process.env.BLOOD_E2E_REPO || resolve(here, '../..');
const SERVER_BIN = process.env.BLOOD_E2E_BIN || join(REPO_ROOT, '.tmp/blood/ramen');
const STATIC_ROOT = join(REPO_ROOT, 'web');

const START_TIMEOUT_MS = 10_000;
const LISTEN_PREFIX = 'E2E_LISTENING ';

const TRANSIENT_NETWORK = /net::ERR_(CONNECTION_REFUSED|CONNECTION_RESET|EMPTY_RESPONSE|CONNECTION_CLOSED|INCOMPLETE_CHUNKED_ENCODING|NETWORK_CHANGED)|Failed to load resource|Failed to fetch|EventSource/i;

export class Daemon {
  constructor(extraArgs = []) {
    this.extraArgs = extraArgs;
    this.dir = mkdtempSync(join(tmpdir(), 'acp-e2e-blood-'));
    this.db = join(this.dir, 'state.db');
    // Isolated HOME outside tmpdir: image preview roots reject a root that is
    // an ancestor of HOME, matching the Go fixture (which uses the real HOME).
    const homeBase = join(REPO_ROOT, '.tmp', 'blood', 'e2e-homes');
    mkdirSync(homeBase, { recursive: true });
    this.home = mkdtempSync(join(homeBase, 'home-'));
    this.workspace = join(this.dir, 'workspace');
    mkdirSync(this.workspace, { recursive: true });
    writeFileSync(join(this.workspace, 'README.md'), '# e2e workspace\n');
    const git = (...args) => execFileSync('git', ['-c', 'user.name=e2e', '-c', 'user.email=e2e@example.invalid', '-c', 'commit.gpgsign=false', ...args], { cwd: this.workspace, stdio: 'ignore' });
    git('init', '-q');
    git('add', '.');
    git('commit', '-q', '-m', 'init');
    this.port = 0;
    this.url = '';
    this.proc = null;
    this.exited = null;
    this.logs = [];
  }

  async start() {
    let lastErr;
    for (let attempt = 0; attempt < 5; attempt++) {
      try {
        await this.#spawnOnce();
        return this.url;
      } catch (err) {
        lastErr = err;
        if (!this.port) break;
        await new Promise((r) => setTimeout(r, 100 * (attempt + 1)));
      }
    }
    throw lastErr;
  }

  #spawnOnce() {
    const addr = `127.0.0.1:${this.port}`;
    const proc = spawn(SERVER_BIN, [
      '--headless', '--no-auth', '--auto-opencode=false', '--e2e-scripted',
      '--static-root', STATIC_ROOT,
      '-db', this.db, '-addr', addr, '-project-root', this.workspace,
      ...this.extraArgs,
    ], {
      stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, HOME: this.home },
    });
    this.proc = proc;
    this.exited = new Promise((resolve) => proc.once('exit', (code, signal) => resolve({ code, signal })));
    createInterface({ input: proc.stderr }).on('line', (line) => this.logs.push(line));

    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        proc.kill('SIGKILL');
        reject(new Error(`blood ramen did not start within ${START_TIMEOUT_MS}ms\n${this.logs.join('\n')}`));
      }, START_TIMEOUT_MS);
      const onExit = (code, signal) => {
        clearTimeout(timer);
        reject(new Error(`blood ramen exited before listening (code=${code} signal=${signal})\n${this.logs.join('\n')}`));
      };
      proc.once('exit', onExit);
      createInterface({ input: proc.stdout }).on('line', (line) => {
        this.logs.push(line);
        if (!line.startsWith(LISTEN_PREFIX)) return;
        clearTimeout(timer);
        proc.off('exit', onExit);
        this.url = line.slice(LISTEN_PREFIX.length).trim();
        this.port = Number(new URL(this.url).port);
        resolve(this.url);
      });
    });
  }

  async kill() {
    if (!this.proc || this.proc.exitCode !== null || this.proc.signalCode !== null) return;
    this.proc.kill('SIGKILL');
    await this.exited;
  }

  async stop() {
    if (!this.proc || this.proc.exitCode !== null || this.proc.signalCode !== null) return;
    this.proc.kill('SIGTERM');
    const timeout = new Promise((r) => setTimeout(() => r('timeout'), 4_000));
    if ((await Promise.race([this.exited, timeout])) === 'timeout') await this.kill();
  }

  async api(path, init = {}) {
    const res = await fetch(this.url + path, {
      ...init,
      headers: { 'Content-Type': 'application/json', ...(init.headers || {}) },
    });
    if (!res.ok) throw new Error(`${init.method || 'GET'} ${path}: ${res.status} ${await res.text()}`);
    return res.json();
  }
}

async function waitAppReady(page) {
  await expect(page.locator('#sidebar')).toBeVisible();
  await expect(page.locator('#newThreadBtn')).toBeVisible();
  // The Blood static shell can finish loading before the async boot requests
  // (health/models/prefs/threads/projects) settle; wait for them so tests do
  // not click New thread while boot is still about to clear the draft.
  await expect(page.locator('#settingsBtn')).toHaveClass(/is-live/);
  await page.waitForLoadState('networkidle');
}

export const test = base.extend({
  daemonArgs: [[], { option: true }],
  daemon: async ({ daemonArgs }, use, testInfo) => {
    const daemon = new Daemon(daemonArgs);
    await daemon.start();
    try {
      await use(daemon);
    } finally {
      await daemon.stop();
      if (testInfo.status !== testInfo.expectedStatus) {
        await testInfo.attach('ramen-blood.log', { body: daemon.logs.join('\n'), contentType: 'text/plain' });
      }
      rmSync(daemon.dir, { recursive: true, force: true });
      rmSync(daemon.home, { recursive: true, force: true });
    }
  },
  errors: async ({ page }, use) => {
    const seen = [];
    let transientAllowed = false;
    page.on('pageerror', (err) => seen.push(`pageerror: ${err.stack || err.message}`));
    page.on('console', (msg) => {
      if (msg.type() !== 'error') return;
      const text = msg.text();
      if (transientAllowed && TRANSIENT_NETWORK.test(text)) return;
      seen.push(`console.error: ${text}`);
    });
    page.on('crash', () => seen.push('page crashed'));
    page.on('response', (res) => {
      if (res.status() < 400) return;
      if (transientAllowed && res.status() >= 500) return;
      seen.push(`http ${res.status()}: ${res.request().method()} ${res.url()}`);
    });
    const guard = {
      list: seen,
      allowTransientNetwork(on) { transientAllowed = Boolean(on); },
      expectNone() { expect(seen, 'page errors / console.error').toEqual([]); },
    };
    await use(guard);
    guard.expectNone();
  },
  app: async ({ page, daemon, errors }, use) => {
    await page.addInitScript((cwd) => {
      try { localStorage.setItem('ramen.cwd', cwd); } catch { /* ignore */ }
    }, daemon.workspace);
    const originalReload = page.reload.bind(page);
    page.reload = async (...args) => {
      const result = await originalReload(...args);
      await waitAppReady(page);
      return result;
    };
    const app = {
      async open() {
        await page.goto(daemon.url + '/');
        await waitAppReady(page);
        errors.expectNone();
      },
      async newThread(prompt) {
        await page.locator('#newThreadBtn').click();
        await expect(page.locator('#threadTitle')).toHaveText('New thread');
        await expect(page.locator('#composer')).toBeVisible();
        await expect(page.locator('#draftCwdLabel')).toHaveText('workspace');
        await app.send(prompt);
        await expect(page).toHaveURL(/thr_/);
      },
      async send(prompt) {
        const input = page.locator('#promptInput');
        await expect(input).toBeEnabled();
        await input.fill(prompt);
        await page.locator('#sendBtn').click();
      },
      currentThreadId() {
        const match = /thr_[0-9a-f]+/.exec(page.url());
        return match ? match[0] : '';
      },
      async expectSettled() {
        await expect.poll(() => page.evaluate(() => {
          const msgs = document.querySelectorAll('#messagesInner .msg');
          return msgs.length === 0 || !msgs[msgs.length - 1].classList.contains('msg-user');
        })).toBe(true);
        await expect(page.locator('.msg-assistant.is-streaming')).toHaveCount(0);
        await expect(page.locator('#cancelBtn')).toBeHidden();
        await expect(page.locator('#promptInput')).toBeEnabled();
      },
    };
    await use(app);
  },
});

export { expect };
