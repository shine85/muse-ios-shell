// Run the actual page observer and compatibility script in production order.
// The endpoint and WebSocket are real loopback transports; no production calls.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const crypto = require('node:crypto');
const vm = require('node:vm');
const path = require('node:path');
const root = path.join(__dirname, '..');
const timeout = setTimeout(()=>{console.error('FAIL: session diagnostics exceeded 60 seconds');process.exit(1);},60000);
const read = name => fs.readFileSync(path.join(root, 'MuseShell', name), 'utf8');
const embedded = (source, marker) => source.split(marker + ' = #"""')[1].split('"""#')[0];
async function waitFor(predicate,message) {
  const deadline=Date.now()+1000;
  while(Date.now()<deadline) {
    if(predicate()) return;
    await new Promise(resolve=>setTimeout(resolve,5));
  }
  assert.ok(predicate(),message);
}
async function main() {
  const secret = 'PRIVATE_CANARY_SESSION_DIAGNOSTIC';
  const received = [];
  const tokenObservedDuringWake = [];
  let wakeFinished = true;
  const server = http.createServer(async (req, res) => {
    const chunks = []; for await (const chunk of req) chunks.push(chunk);
    received.push(req.url);
    const requestBody = Buffer.concat(chunks).toString();
    if (req.url === '/api/hatch/vm/wake') {
      wakeFinished = false;
      await new Promise(resolve => setTimeout(resolve, 100));
      wakeFinished = true;
    }
    if (req.url === '/api/hatch/token') tokenObservedDuringWake.push(!wakeFinished);
    const rootSettingsAction = req.url === '/' && requestBody === '["settings"]';
    const forbiddenAction = req.url.startsWith('/thread/');
    const authCheckError = req.url.startsWith('/api/auth/check') && requestBody === 'http-error-with-ok';
    res.writeHead(req.url.startsWith('/api/hatch/token') || authCheckError ? 401 : forbiddenAction ? 403 : 201, {'Content-Type':rootSettingsAction ? 'text/x-component' : 'application/json'});
    const tokenError = requestBody === 'unknown-code' ? 'forbidden' : 'hatch_vm_auth_no_match';
    const authCheckBody = authCheckError ? {ok:true,outcome:'validated',access_token:secret,private:secret} : {ok:true,outcome:'validated',access_token:secret,private:secret};
    res.end(rootSettingsAction ? '0:"fixture-flight"\n' : JSON.stringify(req.url.startsWith('/api/hatch/token') ? {code:tokenError,private:secret} : forbiddenAction ? {error:secret,private:secret} : req.url.startsWith('/api/auth/check') ? authCheckBody : {csrf_token:secret,private:secret}));
  });
  server.on('upgrade', (req, socket) => {
    const accept = crypto.createHash('sha1').update(req.headers['sec-websocket-key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: '+accept+'\r\n\r\n');
    socket.once('data', () => { socket.write(Buffer.from([0x88,0x02,0x03,0xe8])); socket.end(); });
  });
  await new Promise(resolve => server.listen(0,'127.0.0.1',resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  const nativeFetch = fetch;
  const events = [];
  const bridgeSource = read('LegacyWebKitAuthBridge.swift');
  const routes = [...bridgeSource.split('static let routes: Set<String> = [')[1].split(']')[0].matchAll(/"([^"]+)"/g)].map(match=>match[1]);
  const documentListeners = new Map();
  let bridgeCalls = 0;
  const context = {Request,Response,Headers,URL,AbortController,DOMException,Uint8Array,TextDecoder,WebSocket,Proxy,Reflect,btoa,atob,performance,setTimeout,clearTimeout,
    location:new URL(origin+'/'),fetch,document:{addEventListener(type,listener){documentListeners.set(type,listener);}},console:{error(){}},webkit:{messageHandlers:{
      shellAuthDiagnostic:{postMessage(event){events.push(event);}},
      shellAuthFetch:{async postMessage(message){
        bridgeCalls += 1;
        const response = await fetch(message.url,{method:'POST',headers:message.headers,body:Buffer.from(message.body,'base64')});
        return {status:response.status,statusText:response.statusText,url:message.url,headers:[...response.headers],body:Buffer.from(await response.arrayBuffer()).toString('base64')};
      }}
    }}};
  context.window=context;context.top=context;vm.createContext(context);
  const observer = '(function(origin){'+embedded(read('AuthDiagnostics.swift'),'private static let pageObserver')+'})('+JSON.stringify(origin)+');';
  const bridge = embedded(bridgeSource,'static let fetchScript').replace('__LEGACY_AUTH_ORIGIN__',JSON.stringify(origin)).replace('__LEGACY_AUTH_ROUTES__',JSON.stringify(routes));
  const webView = read('WebView.swift');
  const observerInstall = webView.indexOf('config.userContentController.addUserScript(authScript)');
  const bridgeInstall = webView.indexOf('config.userContentController.addUserScript(WKUserScript(source: LegacyWebKitAuthBridge.pageScript');
  assert.notEqual(observerInstall, -1, 'The production auth observer installation must be located');
  assert.notEqual(bridgeInstall, -1, 'The production compatibility bridge installation must be located');
  const observerFirst = observerInstall < bridgeInstall;
  for (const script of observerFirst ? [observer,bridge] : [bridge,observer]) vm.runInContext(script,context);
  const settle = () => new Promise(resolve=>setTimeout(resolve,30));
  try {
    const first=await context.fetch(origin+'/api/auth/native/restart',{method:'POST',body:'{}'});
    assert.equal((await first.json()).csrf_token,secret);
    await settle();
    assert.ok(received.includes('/api/auth/native/restart'),'Real request must precede the diagnostic assertion');
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='restart' && e.status===201),'Production installation order must observe a bridged restart response');
    const checked=await context.fetch(origin+'/api/auth/check',{method:'POST',body:'{}'});
    assert.equal(checked.status,201);
    await settle();
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='auth-check' && e.authCheckOK===true && e.authCheckOutcome==='validated' && e.accessTokenType==='string' && e.accessTokenPresent===true),'A successful auth-check must report only fixed business facts and token presence');
    const misleading=await context.fetch(origin+'/api/auth/check',{method:'POST',body:'http-error-with-ok'});
    assert.equal(misleading.status,401);
    await settle();
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='auth-check' && e.status===401 && e.authCheckOutcome==='http-error' && e.authCheckOK===undefined && e.accessTokenPresent===undefined),'An HTTP error must never be reported as a successful auth-check from its body alone');
    const vmName=secret;
    const tokenBody=JSON.stringify({vmAddress:'wss://'+vmName+'.metaaivm.com/',vmName,force_refresh:true});
    const bridgeCallsBeforeToken = bridgeCalls;
    const denied=await context.fetch(origin+'/api/hatch/token',{method:'POST',body:tokenBody});
    assert.equal(denied.status,401);assert.equal((await denied.json()).private,secret);
    await settle();
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='hatch-token' && e.result==='started'),'Token request start must be visible');
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='hatch-token' && e.status===401 && e.errorCode==='hatch_vm_auth_no_match' && Number.isInteger(e.elapsedMs)),'Token HTTP failure, safe error code and duration must be visible');
    assert.equal(bridgeCalls, bridgeCallsBeforeToken, 'VM token acquisition must not enter the native URLSession bridge');
    const tokenRequestCount = received.filter(path=>path==='/api/hatch/token').length;
    const tokenRequestObject = new Request(origin+'/api/hatch/token',{method:'POST',body:tokenBody});
    const tokenRequestResult = await context.fetch(tokenRequestObject);
    assert.equal(tokenRequestResult.status,401,'Request-object token failure must remain visible');
    assert.equal(received.filter(path=>path==='/api/hatch/token').length,tokenRequestCount+1,'Request-object token POST must be sent exactly once');
    assert.equal(bridgeCalls,bridgeCallsBeforeToken,'Request-object token acquisition must bypass native URLSession too');
    await settle();
    assert.ok(events.filter(e=>e.event==='page_auth' && e.stage==='hatch-token' && e.status===401).length >= 2,'Both page-transport token responses must remain diagnosed');
    const settingsHeaders = {Accept:'text/x-component','Content-Type':'text/plain;charset=UTF-8','next-action':'private-action-id','next-router-state-tree':'private-router-state','x-deployment-id':'private-deployment'};
    const settingsResponse = await context.fetch(origin+'/thread/123e4567-e89b-12d3-a456-426614174000',{method:'POST',headers:settingsHeaders,body:'["settings"]'});
    assert.equal(settingsResponse.status,403);
    await settle();
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='usage-settings' && e.route==='usage-settings' && e.method==='POST' && e.status===403 && e.mime==='json' && Number.isInteger(e.elapsedMs)),'Settings Server Action HTTP failure must be diagnosable by fixed route and status');
    assert.ok(!JSON.stringify(events).includes(secret) && !JSON.stringify(events).includes('private-action-id') && !JSON.stringify(events).includes('private-router-state') && !JSON.stringify(events).includes('private-deployment'),'Settings diagnostics must omit response values and Server Action identifiers');
    assert.ok(!JSON.stringify(events).includes('123e4567-e89b-12d3-a456-426614174000'),'Settings diagnostics must omit the conversation identifier');
    await context.fetch(origin+'/thread/123e4567-e89b-12d3-a456-426614174000',{method:'POST',headers:settingsHeaders,body:'["other"]'});
    await settle();
    assert.equal(events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings').length,2,'Only the exact settings action may receive the usage diagnostic label');
    const beforeRootSettings=events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings').length;
    const rootSettingsResponse=await context.fetch(origin+'/',{method:'POST',headers:settingsHeaders,body:'["settings"]'});
    assert.equal(rootSettingsResponse.status,201);
    await settle();
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='usage-settings' && e.mime==='flight'),'Server Action Flight responses must be identified without exposing the response body');
    assert.equal(events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings').length,beforeRootSettings+2,'The exact settings Server Action sent to the Muse root route must be diagnosed');
    await context.fetch(origin+'/',{method:'POST',headers:settingsHeaders,body:'["other"]'});
    await settle();
    assert.equal(events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings').length,beforeRootSettings+2,'Unrelated root Server Actions must not be labeled as usage settings');
    assert.ok(!JSON.stringify(events).includes('private-action-id') && !JSON.stringify(events).includes('private-router-state') && !JSON.stringify(events).includes('private-deployment'),'Root-route settings diagnostics must omit Server Action identifiers');
    const previousSettingsEvents=events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings').length;
    const bridgeCallsBeforeReplacement=bridgeCalls;
    const settingsResponsesBeforeReplacement=events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings' && e.status===403).length;
    let replacementFetchCalls=0;
    context.fetch=function(input,options){replacementFetchCalls++;return nativeFetch.call(this,input,options);};
    assert.equal(context.fetch,context.__shellDiagnosticFetch,'The usage observer must remain installed when Muse wraps fetch without a user gesture');
    assert.equal(context.fetch,context.__shellDiagnosticFetch,'The observer must keep intercepting fetch after replacement without relying on a user gesture');
    const requestCountBeforeReattachedFetch=received.length;
    await context.fetch(origin+'/thread/123e4567-e89b-12d3-a456-426614174000',{method:'POST',headers:settingsHeaders,body:'["settings"]'});
    assert.equal(received.length,requestCountBeforeReattachedFetch+1,'Reattaching the observer must not send a request twice');
    assert.equal(bridgeCalls,bridgeCallsBeforeReplacement+1,'A settings request after fetch replacement must still use the legacy WebKit compatibility bridge');
    assert.equal(replacementFetchCalls,0,'A bridged settings request must not also call the page replacement transport');
    await settle();
    assert.equal(events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings').length,previousSettingsEvents+2,'A settings request after page replacement must be captured');
    const requestSettings=new Request(origin+'/thread/123e4567-e89b-12d3-a456-426614174000',{method:'POST',headers:settingsHeaders,body:'["settings"]'});
    const requestSettingsResponse=await context.fetch(requestSettings);
    assert.equal(requestSettingsResponse.status,403);
    assert.equal(bridgeCalls,bridgeCallsBeforeReplacement+2,'A settings Request object must also use the compatibility bridge');
    assert.equal(replacementFetchCalls,0,'A settings Request object must not fall through to the replacement page fetch');
    await settle();
    assert.equal(events.filter(e=>e.event==='page_auth' && e.stage==='usage-settings' && e.status===403).length,settingsResponsesBeforeReplacement+2,'Both replacement-fetch settings responses must be observed');
    const wakePending = context.__shellCompatibilityFetch(origin+'/api/hatch/vm/wake',{method:'POST',body:'wake-fixture'});
    await waitFor(()=>received.filter(path=>path==='/api/hatch/vm/wake').length===1,'The existing wake must be in flight before token acquisition starts');
    const tokenReplacementCount = received.filter(path=>path==='/api/hatch/token').length;
    const tokenReplacementBridgeCalls = bridgeCalls;
    const tokenPending = context.fetch(origin+'/api/hatch/token',{method:'POST',body:tokenBody});
    await wakePending;
    const tokenReplacementStatus = await tokenPending;
    assert.equal(tokenObservedDuringWake.at(-1),false,'A page fetch replacement must not let token acquisition bypass an active compatibility wake');
    assert.equal(tokenReplacementStatus.status,401,'VM token POST after page fetch replacement must preserve the server response');
    assert.equal(received.filter(path=>path==='/api/hatch/token').length,tokenReplacementCount+1,'Replaced page fetch must send the token POST exactly once');
    assert.equal(bridgeCalls,tokenReplacementBridgeCalls,'VM token POST after page fetch replacement must stay on the replaced page transport');
    assert.equal(replacementFetchCalls,1,'The current page fetch implementation must own the VM token request');
    await settle();
    assert.ok(events.some(e=>e.event==='page_auth' && e.stage==='hatch-token' && e.status===401 && e.errorCode==='hatch_vm_auth_no_match'),'Token failure after fetch replacement must remain diagnosed');
    const requestWake = context.__shellCompatibilityFetch(origin+'/api/hatch/vm/wake',{method:'POST',body:'request-wake-fixture'});
    await new Promise(resolve=>setTimeout(resolve,20));
    const tokenRequestObjectDuringWake = new Request(origin+'/api/hatch/token',{method:'POST',body:tokenBody});
    const tokenRequestPending = context.fetch(tokenRequestObjectDuringWake);
    await requestWake;
    const tokenRequestResponse = await tokenRequestPending;
    assert.equal(tokenRequestResponse.status,401,'A token Request object must retain its response after waiting for wake');
    assert.equal(tokenObservedDuringWake.at(-1),false,'A token Request object must also wait for an active compatibility wake');
    assert.equal(replacementFetchCalls,2,'A token Request object must stay on the current page transport');
    const cancelledWake = context.__shellCompatibilityFetch(origin+'/api/hatch/vm/wake',{method:'POST',body:'cancel-fixture'});
    await waitFor(()=>received.filter(path=>path==='/api/hatch/vm/wake').length===3,'The next wake must be in flight before testing token cancellation');
    const tokenCountBeforeCancel = received.filter(path=>path==='/api/hatch/token').length;
    const tokenAbort = new AbortController();
    const cancelledTokenRequest = new Request(origin+'/api/hatch/token',{method:'POST',body:tokenBody,signal:tokenAbort.signal});
    const cancelledToken = context.fetch(cancelledTokenRequest);
    tokenAbort.abort();
    await assert.rejects(cancelledToken,error=>error.name==='AbortError','Cancelling a token while it waits for wake must reject with AbortError');
    await cancelledWake;
    assert.equal(received.filter(path=>path==='/api/hatch/token').length,tokenCountBeforeCancel,'A cancelled token waiting for wake must never reach the server');
    const requestsBeforeUnrelatedReplacementFetch=received.length;
    await context.fetch(origin+'/unrelated',{method:'POST',body:'ordinary'});
    assert.equal(received.length,requestsBeforeUnrelatedReplacementFetch+1,'An unrelated request after replacement must be sent exactly once');
    assert.equal(replacementFetchCalls,3,'Unrelated requests and the token POST must remain on the page replacement fetch');
    const invalidSettingsRequest=new Request(origin+'/thread/123e4567-e89b-12d3-a456-426614174000',{method:'POST',headers:settingsHeaders,body:'["other"]'});
    await context.fetch(invalidSettingsRequest);
    assert.equal(bridgeCalls,bridgeCallsBeforeReplacement+5,'Only the two settings actions and three wakes may enter the native bridge');
    assert.equal(replacementFetchCalls,4,'Only the three token POSTs and one unrelated request may use the page replacement fetch');
    await context.fetch(origin+'/api/hatch/token',{method:'POST',body:'unknown-code'});
    await settle();
    const unverified=events.find(e=>e.event==='page_auth' && e.stage==='hatch-token' && e.status===401 && e.errorCode==='forbidden');
    assert.equal(unverified,undefined,'Unverified server error codes must not be exported');
    context.console.error('[GatewayWS]','Failed to get auth token',{status:403,message:secret,type:'forbidden'});
    assert.ok(events.some(e=>e.event==='gateway' && e.status===403),'Split Gateway logger arguments must be classified');
    await new Promise((resolve,reject)=>{
      const socket=new context.WebSocket(origin.replace('http:','ws:')+'/socket?secret='+secret);
      socket.addEventListener('open',()=>socket.send(secret));
      socket.addEventListener('close',resolve,{once:true});
      socket.addEventListener('error',reject,{once:true});
    });
    assert.ok(events.some(e=>e.event==='websocket' && e.result==='opened' && e.target==='other'),'Real WebSocket open must expose only a fixed target category');
    assert.ok(events.some(e=>e.event==='websocket' && e.result==='closed' && e.code===1000 && e.target==='other'),'Real WebSocket close code and fixed target category must be visible');
    assert.ok(!JSON.stringify(events).includes(secret),'No body, URL query, WebSocket message or error string may enter events');
    console.log('PASS: production observer order, settings 403 classification, token failure/timing, and private diagnostics');
  } finally {server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
}
main().catch(error=>{console.error(error);process.exitCode=1;}).finally(()=>clearTimeout(timeout));
