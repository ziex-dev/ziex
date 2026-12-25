import { defineConfig, devices } from '@playwright/test';

/**
 * Read environment variables from file.
 * https://github.com/motdotla/dotenv
 */
// import dotenv from 'dotenv';
// import path from 'path';
// dotenv.config({ path: path.resolve(__dirname, '.env') });

/**
 * `E2E_RUNTIME=edge` serves the site through workerd (`wrangler dev`, wasm32-freestanding)
 * instead of the native dev server, so the same suite covers the edge runtime.
 */
const edge = process.env.E2E_RUNTIME === 'edge' && !process.env.TEMPLATE_TESTS && !process.env.CSR_BENCH;
const localUrl = edge ? 'http://127.0.0.1:8788' : 'http://localhost:3000';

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
  testDir: './.',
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
    baseURL: new URL(process.env.BASE_URL || localUrl).href,
    // The deployed site sits behind Cloudflare's rate limiting, which bans the runner mid-run
    // (error 1015). A WAF rule skips it for requests carrying this cookie.
    storageState: bypassCookie(),
    trace: 'on-first-retry',
    screenshot: 'only-on-failure',
    video: 'retain-on-failure',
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
      command: process.env.E2E_SERVER_COMMAND
        ? process.env.E2E_SERVER_COMMAND
        : process.env.TEMPLATE_TESTS
        ? 'cd templates/_base && zig build dev'
        : process.env.CSR_BENCH
          ? 'cd bench/ziex && zig build dev'
          : edge
            ? 'cd site && npx wrangler dev --port 8788 --ip 127.0.0.1'
            : 'cd site && zig build dev',

      cwd: '../../',
      url: localUrl,
      // Locally, reuse a server you already started. In CI always start fresh.
      // Template tests historically reused an existing `_base` dev server.
      reuseExistingServer: !process.env.CI,
      // First `zig build dev` compiles the site, playground wasm, and lazy
      // deps (zls, lunasvg, …). That regularly exceeds 5 minutes on a cold
      // GitHub runner, so wait 15 minutes before treating startup as failed.
      timeout: 1000 * 60 * 15,
    },
  }),
});
