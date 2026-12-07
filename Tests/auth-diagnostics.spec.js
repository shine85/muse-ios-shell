const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

const source = fs.readFileSync(path.join(__dirname, '../MuseShell/AuthClient.swift'), 'utf8');
const script = source.match(/private func webFetch[\s\S]*?let js = """\r?\n([\s\S]*?)\r?\n        """/)[1];
let server;
let origin;
const requestID = '01234567-89ab-cdef-0123-456789abcdef';
const forbiddenBody = JSON.stringify({ error: 'Forbidden', contact: 'private@example.test', token: 'body-secret' });

test.beforeAll(async () => {
  server = http.createServer((request, response) => {
    const url = new URL(request.url, 'http://fixture.test');
    if (url.pathname === '/') {
      response.writeHead(200, { 'Content-Type': 'text/html', 'Set-Cookie': 'session=cookie-secret; Path=/' });
      response.end('<!doctype html><title>Local auth diagnostic fixture</title>');
    } else if (url.pathname === '/redirect') {
      response.writeHead(302, { Location: '/api/auth/native/restart?token=query-secret#fragment-secret' });
      response.end();
    } else if (url.pathname === '/success') {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end('{"csrf_token":"success-secret"}');
    } else if (url.pathname === '/api/auth/native/restart' && url.searchParams.has('format')) {
      const format = url.searchParams.get('format');
      response.writeHead(403, {
        'Content-Type': format === 'html' ? 'text/html; private=header-secret' : 'application/json',
        'Cf-Mitigated': format === 'html' ? 'challenge' : 'private-header-secret',
      });
      if (format === 'html') response.end('<!doctype html><title>Private body-secret</title>private@example.test');
      else if (format === 'empty') response.end();
      else if (format === 'text') response.end('private@example.test body-secret');
      else response.end(JSON.stringify({ type: url.searchParams.get('type'), detail: 'private@example.test body-secret', checkpoint_url: 'https://example.test/?token=body-secret' }));
    } else {
      response.writeHead(403, {
        'Content-Type': 'application/json',
        'X-Request-Id': url.searchParams.has('badTrace') ? 'trace-user@example.test' : requestID,
        'Traceparent': '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01',
        'Cf-Ray': '0123456789abcdef-SIN',
        'X-Private-Debug': 'header-secret',
        'Set-Cookie': 'private=response-cookie-secret; Path=/',
      });
      response.end(forbiddenBody);
    }
  });
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  origin = `http://127.0.0.1:${server.address().port}`;
});

test.afterAll(async () => {
  if (server) await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
});

async function fetchWithProductionScript(page, path_, method = 'GET') {
  return page.evaluate(async ({ script, url, method }) => {
    const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
    return new AsyncFunction('url', 'method', 'headersJSON', 'body', script)(
      url, method, method === 'POST' ? '{"Content-Type":"application/json"}' : '{}', method === 'POST' ? '{"resume":false}' : null);
  }, { script, url: origin + path_, method });
}

// Removing failure metadata loses the only device evidence distinguishing
// a same-origin rejection from an auth redirect or a different active page.
test('HTTP rejection preserves status and body while reporting safe response metadata', async ({ page }) => {
  await page.goto(origin + '/?email=page-secret#page-fragment');
  const result = await fetchWithProductionScript(page, '/api/auth/native/restart?token=query-secret#fragment-secret');
  expect(result.status).toBe(403);
  expect(result.text).toBe(forbiddenBody);
  expect(result.diagnostic).toContain(`pageOrigin=${origin}`);
  expect(result.diagnostic).toContain(`responseURL=${origin}/api/auth/native/restart`);
  expect(result.diagnostic).toContain('status=403');
  expect(result.diagnostic).toContain('redirected=false');
  expect(result.diagnostic).toContain('responseType=basic');
  expect(result.diagnostic).toContain(`x-request-id=${requestID}`);
  expect(result.diagnostic).toContain('cf-ray=0123456789abcdef-SIN');
  expect(result.diagnostic).toContain('traceparent=00-0123456789abcdef0123456789abcdef-0123456789abcdef-01');
  expect(result.diagnostic).not.toMatch(/secret|example|token=|email=|fragment|Set-Cookie|X-Private/i);
});

// A raw response URL or arbitrary tracing header would leak user data.
test('diagnostic redacts unknown paths and rejects non-tracing header values', async ({ page }) => {
  await page.goto(origin);
  const result = await fetchWithProductionScript(page, '/account/private@example.test/session-secret?badTrace=1');
  expect(result.diagnostic).toContain(`responseURL=${origin}/<redacted>`);
  expect(result.diagnostic).not.toMatch(/private|example|secret|badTrace|x-request-id=/i);
});

test('diagnostic identifies a redirect without exposing its query or fragment', async ({ page }) => {
  await page.goto(origin);
  const result = await fetchWithProductionScript(page, '/redirect');
  expect(result.status).toBe(403);
  expect(result.diagnostic).toContain('redirected=true');
  expect(result.diagnostic).toContain(`responseURL=${origin}/api/auth/native/restart`);
  expect(result.diagnostic).not.toMatch(/query-secret|fragment-secret/);
});

test('successful authentication response does not create an error diagnostic', async ({ page }) => {
  await page.goto(origin);
  const result = await fetchWithProductionScript(page, '/success');
  expect(result.status).toBe(200);
  expect(JSON.parse(result.text)).toEqual({ csrf_token: 'success-secret' });
  expect(result.diagnostic).toBeNull();
});

// Losing the problem classification makes a device-side checkpoint or CSRF
// rejection indistinguishable from a generic 403. Raw body fields must stay private.
test('POST restart classifies known API problems without copying response details', async ({ page }) => {
  await page.goto(origin);
  for (const type of ['checkpointRequired', 'csrfFailed', 'authFlowExpired', 'regionNotSupported']) {
    const result = await fetchWithProductionScript(page, '/api/auth/native/restart?format=json&type=' + type, 'POST');
    expect(result.status).toBe(403);
    expect(result.diagnostic).toContain('responseFormat=json');
    expect(result.diagnostic).toContain('contentType=application/json');
    expect(result.diagnostic).toContain('problemType=' + type);
    expect(result.diagnostic).not.toMatch(/secret|example|checkpoint_url|detail=|cfMitigated=/);
  }
});

test('unknown and invalid problem types never enter the device diagnostic', async ({ page }) => {
  await page.goto(origin);
  for (const type of ['private_token_123', 'user@example.test', 'x'.repeat(200)]) {
    const result = await fetchWithProductionScript(page, '/api/auth/native/restart?format=json&type=' + encodeURIComponent(type), 'POST');
    expect(result.diagnostic).toContain('problemType=unrecognized');
    expect(result.diagnostic).not.toContain(type);
    expect(result.diagnostic).not.toMatch(/secret|example/);
  }
});

test('HTML challenge classification excludes body text and content type parameters', async ({ page }) => {
  await page.goto(origin);
  const result = await fetchWithProductionScript(page, '/api/auth/native/restart?format=html', 'POST');
  expect(result.diagnostic).toContain('responseFormat=html');
  expect(result.diagnostic).toContain('contentType=text/html');
  expect(result.diagnostic).toContain('cfMitigated=challenge');
  expect(result.diagnostic).not.toMatch(/secret|example|title|private=/);
});

test('empty and invalid JSON responses retain their actual format', async ({ page }) => {
  await page.goto(origin);
  for (const format of ['empty', 'text']) {
    const result = await fetchWithProductionScript(page, '/api/auth/native/restart?format=' + format, 'POST');
    expect(result.diagnostic).toContain('responseFormat=' + format);
    expect(result.diagnostic).not.toMatch(/secret|example|problemType=|cfMitigated=/);
  }
});
