// Execute the actual bridge against real Blob, FileReader and DOM behavior.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { webkit, chromium } = require('playwright');
const file = path.join(__dirname, '../MuseShell/FilePreviewBridge.swift');
const text = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
const script = text.includes('static let script = #"""') ? text.split('static let script = #"""')[1].split('"""#')[0] : '';
const cases = [];
function test(name, run) { cases.push({ name, run }); }
async function mount(page, html = '') {
  await page.addInitScript(() => {
    window.received = [];
    window.webkit = {messageHandlers:{shellFilePreview:{postMessage(value){window.received.push(value);}}}};
  });
  await page.route('http://preview.test/**', route => route.fulfill({contentType:'text/html', body:html}));
  await page.goto('http://preview.test/');
  await page.evaluate(script);
}

// Leaving the old click path active either navigates away or omits the real bytes.
test('blob PDF click sends one real byte payload without leaving the chat', async page => {
  await mount(page);
  await page.evaluate(() => {
    const a = document.createElement('a'); a.id = 'file'; a.download = 'report.pdf';
    a.href = URL.createObjectURL(new Blob(['%PDF-fixture-bytes'], {type:'application/pdf'}));
    a.textContent = 'open'; document.body.appendChild(a); a.click();
  });
  await page.waitForFunction(() => window.received.some(x => x.kind === 'data'));
  const messages = await page.evaluate(() => window.received);
  assert.equal(messages.filter(x => x.kind === 'begin').length, 1);
  const data = messages.filter(x => x.kind === 'data'); assert.equal(data.length, 1);
  assert.equal(Buffer.from(data[0].data, 'base64').toString(), '%PDF-fixture-bytes');
  assert.equal(data[0].mimeType, 'application/pdf');
  assert.equal(page.url(), 'http://preview.test/');
});

// A once-only DOM scan misses attachments added by React; repeated scans must not reopen them.
test('dynamic data PDF embedding is read once and ordinary frames stay intact', async page => {
  await mount(page, '<iframe id=ordinary srcdoc="<p>login</p>"></iframe>');
  await page.evaluate(() => {
    const embed = document.createElement('embed'); embed.type = 'application/pdf';
    embed.src = 'data:application/pdf;base64,JVBERi1maXh0dXJlLWJ5dGVz'; document.body.appendChild(embed);
  });
  await page.waitForFunction(() => window.received.some(x => x.kind === 'data'));
  await page.evaluate(() => {document.body.appendChild(document.createElement('span')); window.dispatchEvent(new Event('resize'));});
  await page.waitForTimeout(100);
  assert.equal(await page.evaluate(() => window.received.filter(x => x.kind === 'data').length), 1);
  assert.equal(await page.locator('#ordinary').getAttribute('srcdoc'), '<p>login</p>');
});

// Fetching an HTTP embed automatically duplicates the existing renderer request.
test('HTTP PDF embedding offers an explicit action and never fetches it in JS', async page => {
  let gets = 0;
  await mount(page);
  await page.route('http://files.test/**', route => { gets++; return route.fulfill({contentType:'application/pdf', body:'%PDF fixture'}); });
  await page.evaluate(() => {
    const e = document.createElement('object'); e.type = 'application/pdf'; e.data = 'http://files.test/document'; document.body.appendChild(e);
  });
  const action = page.getByRole('button', {name:'在 App 内阅读 PDF'});
  await action.waitFor();
  assert.deepEqual(await page.evaluate(() => window.received), []);
  await action.click();
  const messages = await page.evaluate(() => window.received);
  assert.equal(messages.length, 1); assert.equal(messages[0].kind, 'remote');
  assert.equal(messages[0].url, 'http://files.test/document');
  assert.ok(gets <= 1, 'the bridge fetched the HTTP resource a second time');
});

// Errors must be terminal messages, not swallowed promises or empty successful files.
test('revoked blob reports failure and ordinary HTTP links remain native', async page => {
  await mount(page, '<a id=http href="http://preview.test/report.pdf" download>HTTP</a>');
  await page.evaluate(() => {
    const a=document.createElement('a'); a.download='bad.pdf'; a.href=URL.createObjectURL(new Blob(['x'],{type:'application/pdf'}));
    URL.revokeObjectURL(a.href); document.body.appendChild(a); a.click();
  });
  await page.waitForFunction(() => window.received.some(x => x.kind === 'error'));
  assert.equal(await page.evaluate(() => window.received.filter(x=>x.kind==='data').length), 0);
  assert.equal(await page.evaluate(() => {const event = new MouseEvent('click',{bubbles:true,cancelable:true}); return document.querySelector('#http').dispatchEvent(event);}), true);
});

// A detached or repurposed embed must not leave an action that reopens an old file.
test('PDF actions follow source changes and disappear with their embed', async page => {
  await mount(page, '<object id=file type="application/pdf" data="http://files.test/old.pdf"></object>');
  const action = page.getByRole('button', {name:'在 App 内阅读 PDF'});
  await action.waitFor();
  await page.locator('#file').evaluate(el => {el.type='text/html';el.data='about:blank';});
  await page.waitForTimeout(80);
  assert.equal(await action.count(), 0, 'obsolete PDF action remained after source changed');
  await page.locator('#file').evaluate(el => {el.type='application/pdf';el.data='http://files.test/new.pdf';});
  await action.waitFor();
  await action.click();
  assert.equal(await page.evaluate(() => window.received.at(-1).url), 'http://files.test/new.pdf');
  await page.locator('#file').evaluate(el => el.remove());
  await page.waitForTimeout(80);
  assert.equal(await action.count(), 0, 'detached PDF left a live action');
});

// A completed PDF still belongs to its source document until that document leaves.
test('pagehide invalidates completed local PDF sources exactly once', async page => {
  await mount(page);
  await page.evaluate(() => {
    const embed=document.createElement('embed');embed.type='application/pdf';
    embed.src='data:application/pdf;base64,JVBERi1maXh0dXJlLWJ5dGVz';document.body.appendChild(embed);
  });
  await page.waitForFunction(() => window.received.some(x => x.kind==='data'));
  await page.evaluate(() => {window.dispatchEvent(new Event('pagehide'));window.dispatchEvent(new Event('pagehide'));});
  const messages=await page.evaluate(() => window.received);
  const id=messages.find(x => x.kind==='begin').id;
  assert.equal(messages.filter(x => x.kind==='cancel' && x.id===id).length,1,'completed PDF source was not invalidated exactly once');
});

// Cancelling a real in-flight read must suppress its late byte payload.
test('cancelled local reads never deliver late success or error', async page => {
  await mount(page);
  await page.evaluate(() => {
    const anchor=document.createElement('a');anchor.download='large.pdf';
    anchor.href=URL.createObjectURL(new Blob([new Uint8Array(8*1024*1024)],{type:'application/pdf'}));
    document.body.appendChild(anchor);anchor.click();
    window.__museCancelFilePreview(window.received.find(x=>x.kind==='begin').id);
  });
  await page.waitForTimeout(150);
  assert.equal(await page.evaluate(() => window.received.filter(x=>x.kind!=='begin').length),0);
});

// Removing the inline mount used to leave ordinary files in the share-only path.
test('ordinary blob creates a real inline mount, keeps source identity and closes explicitly', async page => {
  await mount(page, '<p id=chat>unchanged chat</p>');
  await page.evaluate(() => {
    const a=document.createElement('a');a.download='notes.txt';a.href=URL.createObjectURL(new Blob(['hello 文本'],{type:'text/plain'}));
    document.body.appendChild(a);a.click();
  });
  await page.waitForFunction(() => window.received.some(x=>x.kind==='data'));
  const begin=await page.evaluate(()=>window.received.find(x=>x.kind==='begin'));
  assert.equal(begin.inline,true);
  const slot=page.locator('[data-shell-document-slot]');
  assert.equal(await slot.count(),1);
  assert.equal(await page.locator('#chat').textContent(),'unchanged chat');
  const geometry=await page.evaluate(()=>window.received.find(x=>x.kind==='layout'));
  assert.equal(geometry.id,begin.id);assert.ok(geometry.rect.width>0 && geometry.rect.height>=240);
  await slot.getByRole('button',{name:'关闭预览'}).click();
  assert.equal(await slot.count(),0);
  assert.equal(await page.evaluate(id=>window.received.filter(x=>x.kind==='cancel'&&x.id===id).length,begin.id),1);
});

// A second GET would lose original POST/cookies; claiming only supplies a mount.
test('HTTP download preserves navigation and can claim the original attachment location once',async page=>{
  await mount(page,'<div id=message><a id=file download=sheet.xlsx href="http://files.test/sheet">sheet.xlsx</a></div>');
  assert.equal(await page.locator('#file').evaluate(el=>el.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}))),true);
  const claimed=await page.evaluate(()=>typeof window.__museClaimFileDownload==='function'&&window.__museClaimFileDownload('native-file','http://files.test/sheet','GET'));
  assert.equal(claimed,true);
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('duplicate-file','http://files.test/sheet','GET')),false);
  assert.equal(await page.locator('#message [data-shell-document-slot]').count(),1);
  assert.equal(await page.evaluate(()=>window.received.filter(x=>x.kind==='remote').length),0);
  await page.locator('#message').evaluate(el=>el.remove());
  await page.waitForFunction(()=>window.received.some(x=>x.kind==='cancel'&&x.id==='native-file'));
});

test('HTTP source claims correlate URL and method and reject replacement and ambiguity',async page=>{
  await mount(page,'<a id=a download href="http://files.test/a">A</a><a id=b download href="http://files.test/b">B</a>');
  await page.evaluate(()=>{for(const id of ['a','b'])document.getElementById(id).dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));});
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('wrong','http://files.test/a','POST')),false);
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('A','http://files.test/a','GET')),true);
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('B','http://files.test/b','GET')),true);
  assert.equal(await page.locator('#a + [data-shell-document-slot="A"]').count(),1);
  await page.locator('#a').evaluate(el=>el.href='http://files.test/replaced');
  await page.waitForFunction(()=>window.received.some(x=>x.kind==='cancel'&&x.id==='A'));
  await page.evaluate(()=>window.dispatchEvent(new Event('pagehide')));
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('late','http://files.test/b','GET')),false);
});

test('inline geometry follows container scrolling and source hiding',async page=>{
  await mount(page,'<div id=container style="height:180px;overflow:auto;width:300px"><a id=file download=notes.txt>read</a></div>');
  await page.evaluate(()=>{const a=document.getElementById('file');a.href=URL.createObjectURL(new Blob(['hello'],{type:'text/plain'}));a.click();});
  await page.waitForFunction(()=>window.received.some(x=>x.kind==='data'));
  const id=await page.evaluate(()=>window.received.find(x=>x.kind==='begin').id);
  const before=await page.evaluate(()=>window.received.filter(x=>x.kind==='layout').at(-1));
  assert.ok(before.clip.height<before.rect.height&&before.clip.height>0);
  await page.locator('#container').evaluate(el=>el.scrollTop=80);
  await page.waitForFunction(y=>window.received.filter(x=>x.kind==='layout').at(-1).rect.y<y,before.rect.y);
  const after=await page.evaluate(()=>window.received.filter(x=>x.kind==='layout').at(-1));
  assert.ok(after.rect.y<before.rect.y,JSON.stringify({before,after,scroll:await page.locator('#container').evaluate(el=>el.scrollTop)}));
  await page.locator('#file').evaluate(el=>el.style.display='none');
  await page.waitForFunction(id=>window.received.some(x=>x.kind==='cancel'&&x.id===id),id);
  assert.equal(await page.locator('[data-shell-document-slot]').count(),0);
});

test('child frame geometry converts CSS scale and follows parent scrolling',async page=>{
  await mount(page,'<div style="height:700px"></div><iframe style="width:300px;height:500px;transform:scale(.75);transform-origin:top left" srcdoc="<a id=file download=notes.txt>打开</a>"></iframe><div style="height:900px"></div>');
  const frame=page.frames().find(x=>x!==page.mainFrame());
  await frame.evaluate(script);
  await frame.evaluate(()=>{const a=document.getElementById('file');a.href=URL.createObjectURL(new Blob(['hello'],{type:'text/plain'}));a.click();});
  await page.waitForFunction(()=>window.received.some(x=>x.kind==='layout'));
  const before=await page.evaluate(()=>window.received.filter(x=>x.kind==='layout').at(-1));
  const local=await frame.evaluate(()=>document.querySelector('[data-shell-document-slot]').lastElementChild.getBoundingClientRect().width);
  assert.ok(Math.abs(before.rect.width-local*.75)<2);
  await page.evaluate(()=>window.scrollTo(0,300));
  await page.waitForFunction(y=>window.received.filter(x=>x.kind==='layout').at(-1).rect.y<y,before.rect.y);
  await page.locator('iframe').evaluate(el=>el.remove());
  await page.waitForFunction(()=>window.received.some(x=>x.kind==='layout'&&x.removed===true));
});

test('same-request sources are ambiguous and forms preserve POST identity',async page=>{
  await mount(page,'<a id=a download href="http://files.test/same">A</a><a id=b download href="http://files.test/same">B</a><form id=form method=post action="http://files.test/submit"></form>');
  await page.evaluate(()=>{for(const id of ['a','b'])document.getElementById(id).dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));});
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('ambiguous','http://files.test/same','GET')),false);
  await page.locator('#form').evaluate(el=>el.dispatchEvent(new Event('submit',{bubbles:true,cancelable:true})));
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('wrong','http://files.test/submit','GET')),false);
  assert.equal(await page.evaluate(()=>window.__museClaimFileDownload('form-file','http://files.test/submit','POST')),true);
});

(async () => {
  const engine=process.env.PREVIEW_BROWSER || 'webkit'; const browser=await ({webkit,chromium}[engine]).launch({headless:true}); let failures=0;
  try { for(const t of cases) { const page=await browser.newPage(); try {await t.run(page); console.log('PASS '+t.name);} catch(error){failures++; console.error('FAIL '+t.name+': '+error.message);} finally{await page.close();} } } finally { await browser.close(); }
  console.log(`${cases.length-failures}/${cases.length} passed (${engine})`); process.exitCode=failures?1:0;
})().catch(error=>{console.error(error);process.exitCode=1;});
