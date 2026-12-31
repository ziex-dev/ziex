import { defineConfig, devices } from '@playwright/test';

/**
 * Read environment variables from file.
 * https://github.com/motdotla/dotenv
 */
// import dotenv from 'dotenv';
// import path from 'path';
// dotenv.config({ path: path.resolve(__dirname, '.env') });

type Server = { specs: string[]; url: string; command: string };

/** Which server the specs run against. `E2E_SUITE` picks the e2e app (default) or the site. */
const servers: Record<string, Server> = {
  app: { specs: ['app/**'], url: 'http://localhost:3100', command: 'cd test/e2e/app && PORT=3100 zig build dev' },
  site: { specs: ['site/**', 'template/**', 'bench/**'], url: 'http://localhost:3000', command: 'cd site && zig build dev' },
  template: { specs: ['template/**'], url: 'http://localhost:3000', command: 'cd templates/_base && zig build dev' },
  bench: { specs: ['bench/**'], url: 'http://localhost:3000', command: 'cd bench/ziex && zig build dev' },
};

/** `E2E_RUNTIME=edge` serves the same suite through workerd (wasm32-freestanding) instead. */
const edgeServers: Record<string, Pick<Server, 'url' | 'command'>> = {
  app: { url: 'http://127.0.0.1:8789', command: 'cd test/e2e/app && npx wrangler dev --port 8789 --ip 127.0.0.1' },
  site: { url: 'http://127.0.0.1:8788', command: 'cd site && npx cf dev -- --port 8788 --ip 127.0.0.1' },
};

const suite = process.env.TEMPLATE_TESTS ? 'template' : process.env.CSR_BENCH ? 'bench' : process.env.E2E_SUITE || 'app';
if (!servers[suite]) throw new Error(`unknown E2E_SUITE: ${suite} (expected app or site)`);
const server: Server = { ...servers[suite], ...(process.env.E2E_RUNTIME === 'edge' && edgeServers[suite]) };

/** `ziex_e2e=<E2E_BYPASS_TOKEN>` for the deployed site's host only, when both are set. */
function bypassCookie() {
  const token = process.env.E2E_BYPASS_TOKEN;
  if (!token || !process.env.BASE_URL) return undefined;
  const { hostname } = new URL(process.env.BASE_URL);
  return {
    cookies: [{ name: 'ziex_e2e', value: token, domain: hostname, path: '/', expires: -1, httpOnly: true, secure: true, sameSite: 'Lax' as const }],
    origins: [],
  };
}

/**
 * See https://playwright.dev/docs/test-configuration.
 */
export default defineConfig({
  testDir: './specs',
  testMatch: server.specs.map((dir) => `${dir}/*.spec.ts`),
  /* Run tests in files in parallel */
  fullyParallel: true,
  /* Fail the build on CI if you accidentally left test.only in the source code. */
  forbidOnly: !!process.env.CI,
  /* Retry on CI only */
  retries: process.env.CI ? 2 : 1,
  /* Opt out of parallel tests on CI. */
  workers: process.env.CI ? 1 : undefined,
  /* Reporter to use. See https://playwright.dev/docs/test-reporters */
  reporter: 'html',
  /* Shared settings for all the projects below. See https://playwright.dev/docs/api/class-testoptions. */
  use: {
    baseURL: new URL(process.env.BASE_URL || server.url).href,
    // The deployed site sits behind Cloudflare's rate limiting, which bans the runner mid-run
    // (error 1015). A WAF rule skips it for requests carrying this cookie.
    storageState: bypassCookie(),
    trace: 'on-first-retry',
    screenshot: 'only-on-failure',
    // Recording every test to keep the failed ones' slows the whole run.
    video: 'on-first-retry',
  },

  /* Configure projects for major browsers */
  // projects: [
  //   {
  //     name: 'chromium',
  //     use: { ...devices['Desktop Chrome'] },
  //   },

  //   {
  //     name: 'firefox',
  //     use: { ...devices['Desktop Firefox'] },
  //   },

  //   {
  //     name: 'webkit',
  //     use: { ...devices['Desktop Safari'] },
  //   },

    /* Test against mobile viewports. */
    // {
    //   name: 'Mobile Chrome',
    //   use: { ...devices['Pixel 5'] },
    // },
    // {
    //   name: 'Mobile Safari',
    //   use: { ...devices['iPhone 12'] },
    // },

    /* Test against branded browsers. */
    // {
    //   name: 'Microsoft Edge',
    //   use: { ...devices['Desktop Edge'], channel: 'msedge' },
    // },
    // {
    //   name: 'Google Chrome',
    //   use: { ...devices['Desktop Chrome'], channel: 'chrome' },
    // },
  // ],

  ...(!process.env.BASE_URL && {
    webServer: {
      // CI sets E2E_SERVER_COMMAND to serve a prebuilt artifact instead of compiling.
      command: process.env.E2E_SERVER_COMMAND || server.command,
      cwd: '../../',
      env: process.env.E2E_RUNTIME === 'edge' ? {} : { QUEUE_URL: 'db:jobs' },
      url: server.url,
      // Locally, reuse a server you already started. In CI always start fresh.
      // Template tests historically reused an existing `_base` dev server.
      reuseExistingServer: !process.env.CI,
      // The first site build compiles playground wasm and lazy deps (zls, lunasvg, …), which
      // regularly exceeds 5 minutes on a cold machine.
      timeout: 1000 * 60 * 15,
    },
  }),
});
