// Runs the shipped observer against loopback HTTP, real fetch/XHR and WebKit DOM.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const playwright = require('playwright');
const file = path.join(__dirname, '../MuseShell/FilePreviewDiagnostics.swift');
const source = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
const embedded = marker => source.includes(marker+' = #"""') ? source.split(marker+' = #"""')[1].split('"""#')[0] : '';
const observer = embedded('static let script');
const summary = embedded('static let summaryScript');
const authSource=fs.readFileSync(path.join(__dirname,'../MuseShell/AuthDiagnostics.swift'),'utf8');
const authObserver=authSource.split('private static let pageObserver = #"""')[1].split('"""#')[0];
const authSummary=authSource.split('static let pageSummaryScript = """')[1].split('"""')[0];
const webViewSource=fs.readFileSync(path.join(__dirname,'../MuseShell/WebView.swift'),'utf8');
const secret = 'PRIVATE_DOCUMENT_CANARY';
const tests = [];
function test(name, run) { tests.push({name, run}); }

// Losing fetch observation hides the HTTP failure; consuming/replaying it breaks the caller.
test('fetch failures keep status and caller bytes without replaying POST or exporting secrets', async (page,origin,requests) => {
  const result = await page.evaluate(async secret => {
    const response = await fetch('/denied?token='+secret,{method:'POST',headers:{'X-Private':secret},body:secret});
    return {status:response.status,body:await response.text()};
  },secret);
  assert.deepEqual(result,{status:403,body:secret});
  await page.waitForTimeout(30);
  const events = await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='fetch' && e.result==='response' && e.status===403 && e.method==='POST'),'403 must be visible');
  assert.equal(requests.filter(r=>r.path.startsWith('/denied')).length,1);
  assert.equal(requests.find(r=>r.path.startsWith('/denied')).body,secret);
  assert.ok(!JSON.stringify(events).includes(secret));
});

// XHR-only download handlers would otherwise be invisible.
test('XHR HTTP and transport failures remain visible without changing callbacks', async page => {
  const result = await page.evaluate(async () => {
    const denied = await new Promise(resolve=>{const x=new XMLHttpRequest();x.open('GET','/denied');x.onload=()=>resolve(x.status);x.send();});
    const failed = await new Promise(resolve=>{const x=new XMLHttpRequest();x.open('GET','/broken');x.onerror=()=>resolve('error');x.send();});
    return {denied,failed};
  });
  assert.deepEqual(result,{denied:403,failed:'error'});
  const events=await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='xhr' && e.status===403));
  assert.ok(events.some(e=>e.source==='xhr' && e.result==='network-error'));
});

// Missing click context cannot distinguish a failed app handler from an adopted download.
test('download-button requests and fixed failure text have only structural labels', async page => {
  await page.evaluate(secret=>{
    const b=document.createElement('button');b.textContent='下载';b.onclick=async()=>{await fetch('/file?private='+secret);const t=document.createElement('div');t.setAttribute('role','alert');t.textContent='下载文件失败';document.body.appendChild(t);};document.body.appendChild(b);b.click();
  },secret);
  await page.waitForFunction(()=>document.querySelector('[role=alert]'));
  await page.waitForTimeout(100);
  const events=await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='click' && e.result==='download'));
  assert.ok(events.some(e=>e.source==='fetch' && e.result==='response' && e.status===200 && e.mime==='word'));
  const report=await page.evaluate(summary || '"{}"');
  const parsed=JSON.parse(report);
  assert.equal(parsed.downloadFailureVisible,true);
  assert.ok(!JSON.stringify({events,parsed}).includes(secret));
});

// Exporting only authentication metadata misses the actual Word renderer geometry.
test('snapshot includes live Word sizes and clipped paragraphs without document text or URLs', async page => {
  await page.evaluate(secret=>{document.body.innerHTML='<div data-file-preview style="width:300px;height:100px;overflow:hidden"><div class=docx-wrapper><section class=docx style="width:800px;height:1000px"><h1 style="font-size:32px">'+secret+'</h1><p style="margin-top:500px">'+secret+'</p></section></div></div><iframe sandbox=allow-scripts srcdoc="<p>private</p>"></iframe>';},secret);
  const text=await page.evaluate(summary || '"{}"');
  const report=JSON.parse(text);
  assert.ok(Array.isArray(report.frames),'frame summaries must exist');
  const nodes=report.frames.flatMap(f=>f.nodes || []);
  assert.ok(nodes.some(n=>n.role==='fixed-page' && n.width===800 && n.height===1000));
  assert.ok(nodes.some(n=>n.role==='paragraph' && n.y>100));
  assert.ok(report.frames.some(f=>f.access==='opaque'),'opaque frame must be explicit');
  assert.ok(!text.includes(secret) && !text.includes('srcdoc') && !text.includes('http:'));
});

// Successful file fetches need their MIME; irrelevant background successes must not fill the ring.
test('successful file responses and fetch rejection retain bounded labels', async page => {
  await page.evaluate(async()=>{await fetch('/file');await fetch('/background');try{await fetch('/broken');}catch(_){} });
  await page.waitForTimeout(30);
  const events=await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='fetch' && e.mime==='word' && e.status===200));
  assert.ok(events.some(e=>e.source==='fetch' && e.result==='network-error'));
  assert.ok(!events.some(e=>e.source==='fetch' && e.mime==='json' && e.status===200));
});

// A black video can be a media pipeline failure even when no file download occurs.
test('media elements expose bounded playback states without exporting source URLs', async page => {
  await page.evaluate(() => {
    const root=document.createElement('section');root.setAttribute('data-file-preview','');
    const video=document.createElement('video');
    video.setAttribute('src','https://private.example/video.mp4?token=PRIVATE_DOCUMENT_CANARY');
    video.setAttribute('controls','');
    root.appendChild(video);document.body.appendChild(root);
    video.dispatchEvent(new Event('loadstart'));
    video.dispatchEvent(new Event('loadedmetadata'));
    video.dispatchEvent(new Event('waiting'));
    video.dispatchEvent(new Event('error'));
  });
  await page.waitForTimeout(30);
  const events=await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='media' && e.result==='state' && e.media==='video'));
  assert.ok(events.some(e=>e.source==='media' && e.result==='failed' && e.media==='video'));
  const report=JSON.parse(await page.evaluate(summary || '"{}"'));
  const media=(report.frames || []).flatMap(f=>f.nodes || []).filter(n=>n.role==='media');
  assert.ok(media.length>=1);
  assert.equal(media[0].srcPresent,true);
  assert.ok(!JSON.stringify({events,report}).includes('PRIVATE_DOCUMENT_CANARY'));
});

test('transient fixed download failure is recorded after its toast disappears', async page => {
  await page.evaluate(()=>{const button=document.createElement('button');button.textContent='下载';button.onclick=()=>{const toast=document.createElement('div');toast.textContent='下载文件失败';document.body.appendChild(toast);setTimeout(()=>toast.remove(),15);};document.body.appendChild(button);button.click();});
  await page.waitForTimeout(60);
  const events=await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='click' && e.result==='failed' && e.state==='download-failure'));
});

test('menu selection and the generated blob link are distinct download steps', async page => {
  await page.evaluate(secret => {
    const menu = document.createElement('div');
    menu.setAttribute('role', 'menuitem');
    menu.innerHTML = '<span>下载</span>';
    document.body.appendChild(menu);
    menu.firstChild.click();
    const link = document.createElement('a');
    link.download = secret;
    link.href = URL.createObjectURL(new Blob(['x']));
    link.onclick = e => e.preventDefault();
    document.body.appendChild(link);
    link.click();
    URL.revokeObjectURL(link.href);
  }, secret);
  const events = await page.evaluate(() => window.fileEvents.filter(e => e.source === 'click'));
  assert.deepEqual(events.map(e => e.state), ['download-action', 'local-link']);
  assert.ok(!JSON.stringify(events).includes(secret));
});

test('media and download diagnostics survive a rewritten document', async page => {
  await page.evaluate(() => {
    document.open();
    document.write('<section data-file-preview><button id="download">下载</button><video id="media" controls></video></section>');
    document.close();
  });
  await page.waitForTimeout(30);
  await page.locator('#download').evaluate(button => button.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true, view:window})));
  await page.locator('#media').evaluate(video => {
    video.dispatchEvent(new Event('loadstart'));
    video.dispatchEvent(new Event('waiting'));
    video.dispatchEvent(new Event('error'));
  });
  await page.evaluate(() => {
    const toast=document.createElement('div');
    toast.textContent='下载文件失败';
    document.body.appendChild(toast);
  });
  await page.waitForTimeout(50);
  const events=await page.evaluate(()=>window.fileEvents);
  assert.ok(events.some(e=>e.source==='click' && e.result==='download'));
  assert.ok(events.some(e=>e.source==='media' && e.media==='video' && e.state==='waiting'));
  assert.ok(events.some(e=>e.source==='click' && e.result==='failed' && e.state==='download-failure'));
});

// An extra fetch wrapper after authentication must not falsify the exported observer state.
test('production injection order keeps authentication observer activity accurate', async page => {
  assert.equal(JSON.parse(await page.evaluate(authSummary)).fetchObserverActive,true);
  await page.evaluate(()=>window.fetch=function(){return Promise.reject(new Error('site replacement'));});
  assert.equal(JSON.parse(await page.evaluate(authSummary)).fetchObserverActive,false);
});

// A diagnostic rejection handler must not swallow the page's unhandledrejection.
test('uncaught fetch rejection still reaches the page error hook exactly once', async page => {
  await page.evaluate(()=>{window.uncaught=0;window.addEventListener('unhandledrejection',()=>window.uncaught++);fetch('/broken');});
  await page.waitForTimeout(200);
  assert.equal(await page.evaluate(()=>window.uncaught),1);
});

(async()=>{
  const requests=[];
  const server=http.createServer(async(req,res)=>{
    let body='';for await(const chunk of req)body+=chunk;requests.push({path:req.url,body});
    if(req.url==='/broken'){req.socket.destroy();return;}
    const html=req.url==='/';
    res.writeHead(req.url.startsWith('/denied')?403:200,{'Content-Type':html?'text/html':req.url.startsWith('/file')?'application/vnd.openxmlformats-officedocument.wordprocessingml.document':'application/json'});
    res.end(html?'<!doctype html><body></body>':secret);
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const origin='http://127.0.0.1:'+server.address().port;
  const engine=process.env.PREVIEW_BROWSER || 'webkit';
  const browser=await playwright[engine].launch({headless:true});let failures=0;
  try{for(const t of tests){
    const page=await browser.newPage({viewport:{width:390,height:844}});
    await page.addInitScript(()=>{window.fileEvents=[];window.webkit={messageHandlers:{shellFileDiagnostic:{postMessage(event){window.fileEvents.push(event);}}}};});
    const auth='(function(origin){'+authObserver+'})('+JSON.stringify(origin)+');';
    const fileFirst=webViewSource.indexOf('source: FilePreviewDiagnostics.script')<webViewSource.indexOf('source: AuthDiagnostics.pageScript');
    await page.addInitScript((fileFirst?observer+';'+auth:auth+';'+observer));
    try{await page.goto(origin);await t.run(page,origin,requests);console.log('PASS '+t.name);}
    catch(e){failures++;console.error('FAIL '+t.name+': '+e.message);}
    finally{await page.close();}
  }}finally{await browser.close();await new Promise(resolve=>server.close(resolve));}
  console.log((tests.length-failures)+'/'+tests.length+' passed ('+engine+')');process.exitCode=failures?1:0;
})().catch(e=>{console.error(e);process.exitCode=1;});
