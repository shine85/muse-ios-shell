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

async function fetchWithProductionScript(page, path_) {
  return page.evaluate(async ({ script, url }) => {
    const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
    return new AsyncFunction('url', 'method', 'headersJSON', 'body', script)(url, 'GET', '{}', null);
  }, { script, url: origin + path_ });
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
