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
    res.writeHead(403, { 'content-type': 'application/json' });
    res.end('{"error":"forbidden"}');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  let bridgeCalls = 0;
  const context = {
    Request, Response, Headers, URL, AbortController, DOMException, Uint8Array,
    btoa, atob, fetch,
    location: new URL(origin + '/thread/123e4567-e89b-12d3-a456-426614174000'),
    webkit: { messageHandlers: { shellAuthFetch: { postMessage: async () => {
      bridgeCalls += 1;
      throw new Error('Thread actions must remain in WebKit fetch');
    } } } }
  };
  context.window = context;
  context.top = context;
  vm.createContext(context);
  try {
    const source = fs.readFileSync(sourcePath, 'utf8');
    const script = source.split('static let fetchScript = #"""')[1]?.split('"""#')[0];
    assert.ok(script, 'Production fetch script must be available');
    const routes = [...source.split('static let routes: Set<String> = [')[1].split(']')[0].matchAll(/"([^"]+)"/g)].map(match => match[1]);
    vm.runInContext(script
      .replace('__LEGACY_AUTH_ORIGIN__', JSON.stringify(origin))
      .replace('__LEGACY_AUTH_ROUTES__', JSON.stringify(routes)), context);

    const actionHeaders = {
      Accept: 'text/x-component',
      'Content-Type': 'text/plain;charset=UTF-8',
      'next-action': 'fixture-action',
      'next-router-state-tree': 'fixture-state',
      'x-deployment-id': 'fixture-deployment'
    };
    const response = await context.fetch(context.location.href, {
      method: 'POST', headers: actionHeaders, body: '["settings"]'
    });
    assert.equal(response.status, 403, 'The Muse settings action failure must remain visible to the caller');
    assert.equal(bridgeCalls, 0, 'Thread actions must not be replayed through URLSession');
    assert.equal(received.length, 1);
    assert.equal(received[0].path, new URL(context.location.href).pathname);
    assert.equal(received[0].body.toString(), '["settings"]');
    assert.equal(received[0].headers['next-action'], 'fixture-action');
    assert.equal(received[0].headers['sec-fetch-site'], undefined, 'The test must not synthesize browser metadata');
    console.log('PASS: settings Server Action stays on WebKit fetch; 403 remains visible; no native replay or synthetic metadata');
  } finally {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
