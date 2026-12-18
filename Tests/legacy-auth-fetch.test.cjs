// Executes the injected script and a real loopback HTTP endpoint. Swift tests
// separately exercise the actual WebKit message boundary and Cookie store.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const vm = require('node:vm');
const path = require('node:path');
const sourcePath = path.join(__dirname, '../MuseShell/LegacyWebKitAuthBridge.swift');
async function main() {
  const received = [];
  const server = http.createServer(async (req, res) => {
    const chunks = []; for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks); received.push({ path: req.url, body });
    const allowed = req.headers['sec-fetch-site'] === 'same-origin' && req.headers['sec-fetch-dest'] === 'empty';
    res.writeHead(allowed ? 201 : 403, { 'content-type': 'application/json', 'x-fixture': 'kept' });
    res.end(JSON.stringify(allowed ? { ok: true, bytes: body.toString() } : { error: 'Forbidden' }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  let bridged = 0;
  const tasks = new Map();
  const context = { Request, Response, Headers, URL, AbortController, DOMException, Uint8Array, btoa, atob, setTimeout, clearTimeout, location: new URL(origin + '/'), fetch,
    webkit: { messageHandlers: { shellAuthFetch: { postMessage: async message => {
      if (message.action === 'cancel') { tasks.get(message.id)?.abort(); return null; }
      assert.ok(!Object.hasOwn(message, 'userAgent'), 'Page messages must not supply the native UA');
      bridged++; const controller = new AbortController(); tasks.set(message.id, controller);
      try {
        const response = await fetch(message.url, { method: 'POST', headers: { ...message.headers, 'Sec-Fetch-Dest': 'empty', 'Sec-Fetch-Mode': 'cors', 'Sec-Fetch-Site': 'same-origin' }, body: Buffer.from(message.body, 'base64'), signal: controller.signal, redirect: 'manual' });
        return { status: response.status, statusText: response.statusText, url: message.url, headers: [...response.headers], body: Buffer.from(await response.arrayBuffer()).toString('base64') };
      } finally { tasks.delete(message.id); }
    } } } } };
  context.window = context; context.top = context;
  vm.createContext(context);
  try {
    const source = fs.readFileSync(sourcePath, 'utf8');
    const script = source.split('static let fetchScript = #"""')[1]?.split('"""#')[0];
    assert.ok(script, 'Production fetch script must be available');
    const routes = [...source.split('static let routes: Set<String> = [')[1].split(']')[0].matchAll(/"([^"]+)"/g)].map(match => match[1]);
    vm.runInContext(script.replace('__LEGACY_AUTH_ORIGIN__', JSON.stringify(origin)).replace('__LEGACY_AUTH_ROUTES__', JSON.stringify(routes)), context);
    const raw = '{"sample":"字节+/="}';
    const result = await context.fetch(origin + routes[0], { method: 'POST', body: raw, headers: { 'Content-Type': 'application/json' } });
    assert.equal(result.status, 201, 'Legacy official authentication must pass the metadata check');
    assert.equal(result.url, origin + routes[0]); assert.equal(result.type, 'basic'); assert.equal(result.redirected, false);
    assert.equal(result.headers.get('x-fixture'), 'kept');
    const clone = result.clone(); assert.equal(clone.url, result.url); assert.equal(clone.type, 'basic');
    assert.deepEqual(await result.json(), { ok: true, bytes: raw }); assert.equal(result.bodyUsed, true);
    assert.equal((await clone.json()).bytes, raw); assert.equal(received[0].body.toString(), raw);
    const before = bridged;
    await context.fetch(origin + '/api/unrelated', { method: 'POST', body: '{}' });
    await context.fetch(origin + routes[0]);
    assert.equal(bridged, before, 'Other methods/routes must keep original transport');
    const tokenRoute = origin + '/api/hatch/token';
    const tokenCount = received.filter(item => item.path === '/api/hatch/token').length;
    const tokenBridgeCount = bridged;
    assert.equal((await context.fetch(tokenRoute, { method:'POST', body:'token-byte-fixture' })).status, 403);
    assert.equal(bridged, tokenBridgeCount, 'The VM token endpoint must bypass the native URLSession bridge');
    const request = new Request(tokenRoute, { method: 'POST', body: 'token-request-fixture' });
    assert.equal((await context.fetch(request)).status, 403);
    assert.equal(bridged, tokenBridgeCount, 'Request inputs must also keep the VM token endpoint on page fetch');
    assert.equal(received.filter(item => item.path === '/api/hatch/token').length, tokenCount + 2,
      'Each VM token request must be sent exactly once through the page transport');
    const abort = new AbortController(); abort.abort();
    const beforeCancel = bridged;
    await assert.rejects(context.fetch(origin + routes[0], { method: 'POST', body: '{}', signal: abort.signal }), e => e.name === 'AbortError');
    assert.equal(bridged, beforeCancel, 'Pre-cancel must not send');
    let cancelled = false;
    const whileReading = new AbortController();
    const stream = new ReadableStream({
      async pull(controller) { await new Promise(resolve => setTimeout(resolve, 10)); controller.enqueue(new Uint8Array([1,2,3])); },
      cancel() { cancelled = true; }
    });
    const streamingRequest = new Request(origin + routes[0], { method:'POST',body:stream,duplex:'half',signal:whileReading.signal });
    const reading = context.fetch(streamingRequest);
    setTimeout(() => whileReading.abort(), 25);
    await assert.rejects(reading, e => e.name === 'AbortError');
    assert.equal(cancelled,true,'Cancellation must stop the actual request body stream');
    assert.equal(bridged,beforeCancel,'Body-read cancellation must not send');
    const afterHeaders = new AbortController();
    const abortableResponse = await context.fetch(origin+routes[0],{method:'POST',body:'{}',signal:afterHeaders.signal});
    afterHeaders.abort();
    await assert.rejects(abortableResponse.text(),e=>e.name==='AbortError','Abort after fetch resolves must reject unread response body');
    console.log('PASS: actual fetch script preserves bytes/Response/clone and only bridges allowed POSTs; cancellation sends nothing');
  } finally { server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
