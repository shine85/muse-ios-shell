const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

const webViewSource = fs.readFileSync(path.join(__dirname, '../MuseShell/WebView.swift'), 'utf8');
const applicationNameParts = webViewSource.match(/config\.applicationNameForUserAgent = "([^"]*)" \+ systemApplicationName \+ "([^"]*)"/);
if (!applicationNameParts) throw new Error('Browser application name composition is missing');

// This is a simulated iOS 16.2 platform prefix; Chromium cannot run WKWebView.
// Only the compatibility suffix below is extracted from the production configuration.
const platformUserAgent = 'Mozilla/5.0 (iPhone; CPU iPhone OS 16_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko)';
const profileUserAgent = platformUserAgent + ' ' + applicationNameParts[1] + 'Mobile/15E148' + applicationNameParts[2];

let server;
let origin;
const received = [];

test.beforeAll(async () => {
  server = http.createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const entry = { path: request.url, method: request.method, headers: request.headers, body: Buffer.concat(chunks).toString('utf8') };
    received.push(entry);
    if (request.url === '/') {
      response.writeHead(200, { 'Content-Type': 'text/html', 'Set-Cookie': 'browser_session=local-fixture; Path=/; SameSite=Lax' });
      response.end('<!doctype html><title>Local browser request fixture</title>');
    } else {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify(entry));
    }
  });
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  origin = `http://127.0.0.1:${server.address().port}`;
});

test.afterAll(async () => {
  if (server) await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
});

test('simulated mobile page uses the configured browser identity and persistent cookies', async ({ browser }) => {
  const context = await browser.newContext({ userAgent: profileUserAgent });
  try {
    const page = await context.newPage();
    await page.goto(origin);
    const navigation = received.findLast(entry => entry.path === '/');
    const request = await page.evaluate(async () => (await fetch('/profile', { credentials: 'include' })).json());
    expect(navigation.headers['user-agent']).toBe(profileUserAgent);
    expect(request.headers['user-agent']).toBe(navigation.headers['user-agent']);
    expect(await page.evaluate(() => navigator.userAgent)).toBe(request.headers['user-agent']);
    expect(request.headers.cookie).toBe('browser_session=local-fixture');
    expect(request.headers['user-agent']).toMatch(/iPhone OS 16_2.*Version\/16\.2 Mobile\/15E148 Safari\/604\.1$/);
  } finally {
    await context.close();
  }
});

test('preview injection contains no escapes that raw Swift extraction could hide', () => {
  const script = webViewSource.match(/let menuPointerFix = """\r?\n([\s\S]*?)\r?\n        """/)[1];
  // This injection intentionally uses escape-free JS; invalid Swift escapes such
  // as backslash-d must fail before a raw-text JS fixture can mask them.
  expect(script.includes(String.fromCharCode(92))).toBe(false);
});
