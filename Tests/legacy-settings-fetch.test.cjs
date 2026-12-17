const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const vm = require('node:vm');
const path = require('node:path');

const sourcePath = path.join(__dirname, '../MuseShell/LegacyWebKitAuthBridge.swift');

async function main() {
  const received = [];
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    received.push({ path: req.url, method: req.method, headers: req.headers, body: Buffer.concat(chunks) });
    const allowed = req.headers['sec-fetch-site'] === 'same-origin' &&
      req.headers['sec-fetch-mode'] === 'cors' && req.headers['sec-fetch-dest'] === 'empty';
    res.writeHead(allowed ? 201 : 403, { 'content-type': 'application/json' });
    res.end(JSON.stringify(allowed ? { ok: true } : { error: 'forbidden' }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  let bridgeCalls = 0;
  const context = {
    Request, Response, Headers, URL, AbortController, DOMException, Uint8Array,
    btoa, atob, fetch,
    location: new URL(origin + '/'),
    webkit: { messageHandlers: { shellAuthFetch: { postMessage: async message => {
      if (message.action === 'cancel') return null;
      bridgeCalls += 1;
      const response = await fetch(message.url, {
        method: 'POST', headers: { ...message.headers,
          'Sec-Fetch-Site': 'same-origin', 'Sec-Fetch-Mode': 'cors', 'Sec-Fetch-Dest': 'empty' },
        body: Buffer.from(message.body, 'base64'), redirect: 'manual'
      });
      return { status: response.status, statusText: response.statusText, url: message.url,
        headers: [...response.headers], body: Buffer.from(await response.arrayBuffer()).toString('base64') };
    } } } }
  };
  context.window = context;
  context.top = context;
  vm.createContext(context);
  try {
    const source = fs.readFileSync(sourcePath, 'utf8');
    const script = source.split('static let fetchScript = #"""')[1]?.split('"""#')[0];
    assert.ok(script, 'Production fetch script must be available');
    vm.runInContext(script.replace('__LEGACY_AUTH_ORIGIN__', JSON.stringify(origin))
      .replace('__LEGACY_AUTH_ROUTES__', JSON.stringify([])), context);

    const actionHeaders = {
      Accept: 'text/x-component',
      'Content-Type': 'text/plain;charset=UTF-8',
      'next-action': 'fixture-action',
      'next-router-state-tree': 'fixture-state',
      'x-deployment-id': 'fixture-deployment'
    };
    const settings = await context.fetch(context.location.href, {
      method: 'POST', headers: actionHeaders, body: '["settings"]'
    });
    assert.equal(settings.status, 201, 'The exact settings Server Action must use the compatibility bridge');
    assert.equal(bridgeCalls, 1);
    assert.equal(received.length, 1);
    assert.equal(received[0].body.toString(), '["settings"]');
    assert.equal(received[0].headers['sec-fetch-site'], 'same-origin');

    const requestSettings = await context.fetch(new Request(context.location.href, {
      method: 'POST', headers: actionHeaders, body: '["settings"]'
    }));
    assert.equal(requestSettings.status, 201, 'A Request input with the exact settings action must use the compatibility bridge');
    assert.equal(bridgeCalls, 2);

    const before = received.length;
    const ordinary = await context.fetch(context.location.href, { method: 'POST', body: '["other"]' });
    assert.equal(ordinary.status, 403, 'An unrelated root POST must remain on WebKit fetch');
    assert.equal(bridgeCalls, 2);
    assert.equal(received.length, before + 1);

    const missingHeaders = await context.fetch(context.location.href, { method: 'POST', body: '["settings"]' });
    assert.equal(missingHeaders.status, 403, 'An unrecognized settings-shaped POST must remain on WebKit fetch');
    assert.equal(bridgeCalls, 2);

    const malformed = await context.fetch(context.location.href, {
      method: 'POST', headers: actionHeaders, body: '["settings",1]'
    });
    assert.equal(malformed.status, 403, 'A non-exact settings payload must remain on WebKit fetch');
    assert.equal(bridgeCalls, 2);
    console.log('PASS: exact settings action uses native metadata bridge; unrelated and malformed root POSTs stay in WebKit');
  } finally {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
