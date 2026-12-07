const fs = require('node:fs');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

const source = fs.readFileSync(path.join(__dirname, '../MuseShell/WebView.swift'), 'utf8');
const shim = source.match(/let staticBlockShim = """\r?\n([\s\S]*?)\r?\n        """/)[1]
  .replace(/\\\\/g, '\\').replace(/\\"/g, '"');

// Rebuilding a parser-inserted script used to discard noModule and execute
// the site's legacy bundle, replacing fetch/URL on supported browsers.
test('parser nomodule scripts keep native skip semantics while modern chunks execute', async ({ page }) => {
  await page.route('https://fixture.test/**', route => {
    const pathname = new URL(route.request().url()).pathname;
    if (pathname.endsWith('.js')) {
      const body = pathname.endsWith('legacy.js')
        ? 'window.legacyExecuted = true; window.fetch = function() { throw new Error("legacy fetch"); };'
        : 'class ModernChunk { static { window.modernExecuted = (window.modernExecuted || 0) + 1; } }';
      return route.fulfill({ contentType: 'application/javascript', body });
    }
    return route.fulfill({ contentType: 'text/html', body: '<!doctype html><head><script>' + shim +
      '</script><script nomodule src="/_next/static/legacy.js"></script>' +
      '<script async src="/_next/static/modern.js"></script></head><body>fixture</body>' });
  });
  await page.goto('https://fixture.test/');
  await expect.poll(() => page.evaluate(() => window.modernExecuted)).toBe(1);
  expect(await page.evaluate(() => ({ legacy: window.legacyExecuted === true,
    legacyIntercepted: window.__shellLog.some(entry => entry.includes('legacy.js')) })))
    .toEqual({ legacy: false, legacyIntercepted: false });
});

for (const assignment of ['property', 'attribute']) {
  test('dynamic nomodule src uses native ' + assignment + ' semantics', async ({ page }) => {
    await page.route('https://fixture.test/**', route => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>fixture</title>' }));
    await page.goto('https://fixture.test/');
    await page.evaluate(shim);
    const observed = await page.evaluate(assignment => {
      const script = document.createElement('script');
      script.noModule = true;
      if (assignment === 'property') script.src = '/_next/static/legacy.js';
      else script.setAttribute('src', '/_next/static/legacy.js');
      document.head.appendChild(script);
      return { src: script.getAttribute('src'), intercepted: window.__shellLog.some(entry => entry.includes('legacy.js')) };
    }, assignment);
    expect(observed).toEqual({ src: '/_next/static/legacy.js', intercepted: false });
  });
}
