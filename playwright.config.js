const { defineConfig } = require('@playwright/test');

module.exports = defineConfig({
  testDir: './Tests',
  outputDir: 'tmp/test-results',
  timeout: 15000,
  use: {
    headless: true,
    viewport: { width: 390, height: 844 },
    hasTouch: true,
    channel: process.env.PLAYWRIGHT_CHANNEL || undefined,
  },
});
