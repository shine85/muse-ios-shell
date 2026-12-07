const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

const webViewSource = fs.readFileSync(path.join(__dirname, '../MuseShell/WebView.swift'), 'utf8');
const authSource = fs.readFileSync(path.join(__dirname, '../MuseShell/AuthClient.swift'), 'utf8');
const authScript = authSource.match(/private func webFetch[\s\S]*?let js = """\r?\n([\s\S]*?)\r?\n        """/)[1];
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
    if (request.url === '/auth-error') {
      response.writeHead(401, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ type: 'fixtureRejected', detail: 'Rejected fixture request' }));
      return;
    }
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

async function executeAuthScript(page, arguments_) {
  // Follow the native argument contract, including NSNull for an absent body.
  const nativeDefaults = authSource.includes('"body": NSNull()') ? { body: null } : {};
  // Like callAsyncJavaScript, only provided argument keys become JS parameters.
  return page.evaluate(async ({ script, arguments_ }) => {
    const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
    return new AsyncFunction(...Object.keys(arguments_), script)(...Object.values(arguments_));
  }, { script: authScript, arguments_: { ...nativeDefaults, ...arguments_ } });
}

test('simulated mobile browser navigation and production auth fetch share UA, cookies and origin', async ({ browser }) => {
  const context = await browser.newContext({ userAgent: profileUserAgent });
  try {
    const page = await context.newPage();
    await page.goto(origin);
    const navigation = received.findLast(entry => entry.path === '/');
    const result = await executeAuthScript(page, {
      url: origin + '/auth-post', method: 'POST',
      headersJSON: JSON.stringify({ 'Content-Type': 'application/json' }),
      body: JSON.stringify({ operation: 'local-fixture' }),
    });
    const request = JSON.parse(result.text);
    expect(result.status).toBe(200);
    expect(navigation.headers['user-agent']).toBe(profileUserAgent);
    expect(request.headers['user-agent']).toBe(navigation.headers['user-agent']);
    expect(await page.evaluate(() => navigator.userAgent)).toBe(request.headers['user-agent']);
    expect(request.headers.cookie).toBe('browser_session=local-fixture');
    expect(request.headers.origin).toBe(origin);
    expect(request.headers['content-type']).toBe('application/json');
    expect(request.body).toBe('{"operation":"local-fixture"}');
    expect(request.headers['user-agent']).toMatch(/iPhone OS 16_2.*Version\/16\.2 Mobile\/15E148 Safari\/604\.1$/);
  } finally {
    await context.close();
  }
});

test('production auth GET binds an absent body without reading a page global', async ({ browser }) => {
  const context = await browser.newContext({ userAgent: profileUserAgent });
  try {
    const page = await context.newPage();
    await page.goto(origin);
    await page.evaluate(() => { window.body = 'unrelated page state'; });
    const result = await executeAuthScript(page, { url: origin + '/auth-get', method: 'GET', headersJSON: '{}' });
    const request = JSON.parse(result.text);
    expect(result.status).toBe(200);
    expect(request.method).toBe('GET');
    expect(request.body).toBe('');
    expect(request.headers.cookie).toBe('browser_session=local-fixture');
    expect(request.headers['user-agent']).toBe(profileUserAgent);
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

test('production auth fetch returns an HTTP failure to the native status check', async ({ page }) => {
  await page.goto(origin);
  const result = await executeAuthScript(page, { url: origin + '/auth-error', method: 'GET', headersJSON: '{}' });
  expect(result.status).toBe(401);
  expect(JSON.parse(result.text)).toEqual({ type: 'fixtureRejected', detail: 'Rejected fixture request' });
});
