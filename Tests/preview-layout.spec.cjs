// Run with node Tests/preview-layout.spec.cjs. These checks execute the shipped script.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
const playwright = require('playwright');
const sourcePath = path.join(root, 'MuseShell/PreviewLayout.swift');
const source = fs.existsSync(sourcePath) ? fs.readFileSync(sourcePath, 'utf8') : '';
const script = source.includes('static let script = #"""') ? source.split('static let script = #"""')[1].split('"""#')[0] : '';
const webViewSource = fs.readFileSync(path.join(root, 'MuseShell/WebView.swift'), 'utf8');
const menuScript = webViewSource.split('let menuPointerFix = """')[1].split('"""')[0];
const tests = [];
function test(name, body) { tests.push({ name, body }); }
async function install(page, html) {
  page.on('pageerror', error => page.previewErrors.push(error.stack));
  await page.addInitScript({content:script});
  await page.route('http://preview.test/**', route => route.fulfill({contentType:'text/html',body:'<style>html,body{margin:0}*{box-sizing:border-box}</style>'+html}));
  await page.goto('http://preview.test/');
  for (const frame of page.frames()) await frame.evaluate(script);
}
async function eventually(page, fn, description) {
  await page.waitForFunction(fn, null, { timeout: 2500, polling:50 }).catch(async () => {
    const geometry = await page.evaluate(() => ({width:innerWidth, nodes:Array.from(document.querySelectorAll('#page,#pageParent,#mount,.docx-wrapper,[data-file-preview],iframe')).map(el => ({tag:el.tagName,id:el.id,w:el.clientWidth,h:el.clientHeight,rect:el.getBoundingClientRect().width,style:el.getAttribute('style'),child:el.contentDocument ? {body:el.contentDocument.body.className,style:!!el.contentDocument.querySelector('#muse-shell-preview-layout'),pages:Array.from(el.contentDocument.querySelectorAll('section')).map(p=>({width:p.getBoundingClientRect().width,height:p.getBoundingClientRect().height})),height:el.contentDocument.body.scrollHeight}:null}))}));
    throw new Error(description+': '+JSON.stringify(geometry));
  });
}

// Missing semantic sizing/wrapping makes long code spill beyond its 360px host.
test('text and tables stay inside preview while chat and toolbar remain readable', async page => {
  await install(page, '<pre id=chat style="white-space:pre;overflow:visible">'+'chat '.repeat(200)+'</pre>'+
    '<div style="width:360px"><div id=root data-file-preview style="width:900px">'+
    '<button id=toolbar style="font-size:16px">操作</button><pre id=code>'+'long_code_token_'.repeat(140)+'</pre>'+
    '<table id=table style="width:1000px"><tr><td style="min-width:1000px;white-space:nowrap">wide data</td></tr></table></div></div>');
  await eventually(page, () => document.querySelector('#root').getBoundingClientRect().width <= 360.5, 'preview did not fit host');
  const v = await page.evaluate(() => ({root:document.querySelector('#root').scrollWidth,code:document.querySelector('#code').scrollWidth,table:document.querySelector('#table').clientWidth,data:document.querySelector('#table').scrollWidth,font:getComputedStyle(document.querySelector('#toolbar')).fontSize,chat:getComputedStyle(document.querySelector('#chat')).whiteSpace,body:document.body.style.transform}));
  assert.ok(v.root<=361 && v.code<=361 && v.table<=360 && v.data>=1000, JSON.stringify(v));
  assert.equal(v.font,'16px'); assert.equal(v.chat,'pre'); assert.equal(v.body,'');
});

// Fitting both wrapper and page breaks the independently derived 360x450 geometry.
test('fixed pages fit once, compensate height, and leave their toolbar unscaled', async page => {
  await install(page,'<div id=host style="width:360px"><div data-file-preview><button id=toolbar style="height:40px;font-size:16px">下一页</button><div class=docx-wrapper style="display:flex;flex-direction:column;align-items:center"><section id=page class=docx style="width:800px;height:1000px;flex-shrink:0">page one</section><section id=last class=docx style="width:800px;height:1000px;flex-shrink:0">last page</section></div></div></div>');
  await eventually(page,()=>Math.abs(document.querySelector('#page').getBoundingClientRect().width-360)<1,'fixed page did not fit width');
  const v=await page.evaluate(()=>{const a=document.querySelector('#page').getBoundingClientRect();const b=document.querySelector('#last').getBoundingClientRect();return{x:a.x,w:a.width,h:a.height,gap:b.top-a.bottom,font:getComputedStyle(document.querySelector('#toolbar')).fontSize};});
  assert.ok(Math.abs(v.x)<1 && Math.abs(v.h-450)<1 && Math.abs(v.gap)<1,JSON.stringify(v)); assert.equal(v.font,'16px');
  await page.locator('#host').evaluate(el=>el.style.width='280px');
  await eventually(page,()=>Math.abs(document.querySelector('#page').getBoundingClientRect().width-280)<1 && Math.abs(document.querySelector('#page').getBoundingClientRect().height-350)<1,'page did not refit after container resize');
});

// Missing ratio handling squashes fixed-size media and iframe outer boxes.
test('media and iframe outer boxes preserve their declared proportions',async page=>{
  await install(page,'<div data-file-preview style="width:360px"><img id=image width=800 height=400 src="data:image/svg+xml,%3Csvg xmlns=\'http://www.w3.org/2000/svg\' width=\'800\' height=\'400\'/%3E"><canvas id=canvas width=800 height=400></canvas><iframe id=frame width=800 height=400 srcdoc="<div data-preview><pre>'+'widecode'.repeat(200)+'</pre></div>"></iframe></div>');
  await eventually(page,()=>Math.abs(document.querySelector('#frame').getBoundingClientRect().height-180)<2,'iframe ratio was not maintained');
  for(const id of ['image','canvas','frame']){const v=await page.locator('#'+id).evaluate(el=>{const r=el.getBoundingClientRect();return{w:r.width,h:r.height};});assert.ok(Math.abs(v.w-360)<1 && Math.abs(v.h-180)<2,id+': '+JSON.stringify(v));}
  await eventually(page,()=>{const d=document.querySelector('#frame').contentDocument;return d && d.body.scrollWidth<=document.querySelector('#frame').clientWidth+1;},'same-origin HTML did not reflow');
});

// Crossing the sandbox boundary or inventing desktop width alters the inner 900px document.
test('opaque iframe keeps its internal layout and fits only its outer frame',async page=>{
  await install(page,'<div data-file-preview style="width:360px"><iframe id=frame sandbox=allow-scripts width=800 height=400 srcdoc="<div data-file-preview style=\'width:900px\'>foreign renderer</div>"></iframe></div>');
  await eventually(page,()=>Math.abs(document.querySelector('#frame').getBoundingClientRect().width-360)<1 && Math.abs(document.querySelector('#frame').getBoundingClientRect().height-180)<2,'opaque frame did not fit proportionally');
  const frame=page.frames().find(f=>f!==page.mainFrame()); assert.equal(await frame.evaluate(()=>document.querySelector('div').getBoundingClientRect().width),900);
});

// Missing observers or a once-only gate misses late pages, reopening and viewport changes.
test('late content, reopening and viewport rotation all recompute layout',async page=>{
  await install(page,'<div id=mount style="width:100%"></div>');
  await page.evaluate(()=>{document.querySelector('#mount').innerHTML='<div data-file-preview><div class=docx-wrapper><section id=page class=docx style="width:800px;height:1000px">late page</section></div></div>';});
  await eventually(page,()=>Math.abs(document.querySelector('#page').getBoundingClientRect().width-innerWidth)<1,'late page was missed');
  await page.setViewportSize({width:300,height:700});
  // This WebKit runtime can dispatch its resize before viewport metrics settle.
  await page.evaluate(()=>window.dispatchEvent(new Event('resize')));
  await eventually(page,()=>Math.abs(document.querySelector('#page').getBoundingClientRect().width-300)<1,'rotation did not refit');
  await page.evaluate(()=>{document.querySelector('#mount').innerHTML='<div data-file-preview><div class=docx-wrapper><section id=page class=docx style="width:800px;height:1000px">reopened</section></div></div>';});
  await eventually(page,()=>Math.abs(document.querySelector('#page').getBoundingClientRect().width-300)<1,'reopened preview was missed');
});

// Missing viewer ownership guard stacks a shell transform onto renderer-managed zoom.
test('renderer zoom is preserved and takes over from shell fitting',async page=>{
  await install(page,'<div data-file-preview style="width:360px"><div class=docx-wrapper><section id=page class=docx style="width:800px;height:1000px;transform:scale(.8);transform-origin:0 0">viewer</section></div></div>');
  assert.equal(await page.locator('#page').evaluate(el=>el.style.transform),'scale(0.8)');
  await page.locator('#page').evaluate(el=>el.style.transform='none');
  await eventually(page,()=>Math.abs(document.querySelector('#page').getBoundingClientRect().width-360)<1,'shell did not fit after viewer released zoom');
  await page.locator('#page').evaluate(el=>el.style.transform='scale(0.7)'); await page.setViewportSize({width:340,height:700}); await page.waitForTimeout(80);
  assert.equal(await page.locator('#page').evaluate(el=>el.style.transform),'scale(0.7)');
  assert.equal(await page.locator('#page').evaluate(el=>el.style.marginBottom),'');
});

// An all-frame installation must not reformat login/ordinary iframe documents.
test('non-preview iframe and unrelated dialogs keep their original layout',async page=>{
  await install(page,'<div role=dialog style="width:700px"><button>登录</button></div><iframe width=320 height=200 srcdoc="<pre style=\'white-space:pre\'>'+'longauth'.repeat(100)+'</pre>"></iframe>');
  const frame=page.frames().find(f=>f!==page.mainFrame());
  assert.equal(await frame.evaluate(()=>getComputedStyle(document.querySelector('pre')).whiteSpace),'pre');
  assert.equal(await page.locator('[role=dialog]').evaluate(el=>el.getBoundingClientRect().width),700);
});

// A readable same-origin login/player iframe is still ordinary content.
// It must not receive document preview CSS or the embedded body marker.
test('same-origin ordinary iframe is not treated as a document preview',async page=>{
  await install(page,`<div data-file-preview style="width:430px"><iframe id=ordinary width=800 height=400 srcdoc="<pre style='white-space:pre'>${'wide-auth-token '.repeat(120)}</pre><video style='width:800px;height:450px'></video>"></iframe></div>`);
  const frame=page.frames().find(f=>f!==page.mainFrame());
  assert.equal(await frame.evaluate(()=>document.body.className),'');
  assert.equal(await frame.evaluate(()=>!!document.querySelector('#muse-shell-preview-layout')),false);
  assert.equal(await frame.evaluate(()=>getComputedStyle(document.querySelector('pre')).whiteSpace),'pre');
  assert.equal(await frame.evaluate(()=>getComputedStyle(document.querySelector('video')).height),'450px');
});

const wordHTML = '<style>html,body{margin:0}.docx-wrapper{padding:30px 0;display:flex;flex-direction:column;align-items:center}.docx{box-sizing:border-box;flex:none;width:816px;height:1056px;padding:96px;overflow:hidden}</style><div class=docx-wrapper><section id=paper class=docx><p>First paragraph</p><p id=last style="margin-top:700px">Last paragraph</p></section></div>';

// document.open preserves Window globals but erases document/window listeners.
// A stale installed marker must not leave the replacement 816px paper at x=-193.
test('rewritten Word iframe fits its replacement document and tracks later edits',async page=>{
  await page.setViewportSize({width:430,height:873});
  await install(page,'<iframe id=measurement width=600 height=646></iframe><div data-file-preview style="width:430px;height:813px;overflow:auto"><iframe id=word style="width:430px;height:71px;border:0"></iframe></div>');
  const write=()=>page.locator('#word').evaluate((el,html)=>{el.contentDocument.open();el.contentDocument.write(html);el.contentDocument.close();},wordHTML);
  await write();
  await eventually(page,()=>{const p=document.querySelector('#word').contentDocument.querySelector('#paper');return p && Math.abs(p.getBoundingClientRect().width-430)<1 && Math.abs(p.getBoundingClientRect().x)<1;},'rewritten Word paper remained clipped');
  await page.locator('#word').evaluate(el=>{el.contentDocument.querySelector('.docx-wrapper').appendChild(el.contentDocument.querySelector('#paper').cloneNode(true));});
  await eventually(page,()=>document.querySelector('#word').getBoundingClientRect().height>=1173,'late second page remained outside the iframe');
  await write();
  await eventually(page,()=>{const f=document.querySelector('#word');return f.getBoundingClientRect().height>=617 && f.getBoundingClientRect().height<619;},'replacement document kept stale height');
  assert.equal(await page.locator('#measurement').evaluate(el=>el.getBoundingClientRect().width),600);
});

// Treating a Word document like an image preserves an accidental 71px ratio,
// hiding its last paragraph. Its frame must follow laid-out document height.
test('Word iframe height exposes all content and refits after host resize',async page=>{
  await page.setViewportSize({width:430,height:873});
  await install(page,'<div id=host data-file-preview style="width:430px;height:813px;overflow:auto"><div style="width:884px"><iframe id=word style="width:430px;height:71px;border:0" srcdoc="'+wordHTML.replace(/&/g,'&amp;').replace(/"/g,'&quot;')+'"></iframe></div></div>');
  await eventually(page,()=>{const f=document.querySelector('#word'),p=f.contentDocument.querySelector('#paper');return p && Math.abs(f.getBoundingClientRect().width-430)<1 && Math.abs(p.getBoundingClientRect().width-430)<1 && f.getBoundingClientRect().height>=617;},'Word frame did not contain its page');
  const end=await page.locator('#word').evaluate(el=>({bottom:el.contentDocument.querySelector('#last').getBoundingClientRect().bottom,height:el.clientHeight}));
  assert.ok(end.bottom<end.height,JSON.stringify(end));
  await page.locator('#host').evaluate(el=>el.style.width='300px');
  await eventually(page,()=>{const f=document.querySelector('#word'),r=f.contentDocument.querySelector('#paper').getBoundingClientRect();return Math.abs(f.getBoundingClientRect().width-300)<1 && Math.abs(r.width-300)<1 && f.clientHeight>=449 && f.clientHeight<451;},'Word frame did not refit width and height');
});

// Borders belong to the outer frame, and viewport-dependent wrapper min-height
// must not feed extra padding back into that viewport on every layout pass.
test('bordered Word frame contains its content and percentage minimum height settles',async page=>{
  await page.setViewportSize({width:430,height:873});
  const html=wordHTML+'<style>html,body{height:100%}.docx-wrapper{min-height:100%}</style>';
  await install(page,'<div data-file-preview style="width:430px"><iframe id=word width=816 height=71 srcdoc="'+html.replace(/&/g,'&amp;').replace(/"/g,'&quot;')+'"></iframe></div>');
  await eventually(page,()=>{const f=document.querySelector('#word'),p=f.contentDocument.querySelector('#paper');return p && Math.abs(p.getBoundingClientRect().width-426)<1 && f.clientHeight>=612 && f.clientHeight<=613;},'bordered content height did not settle');
  const height=await page.locator('#word').evaluate(el=>el.clientHeight);
  await page.waitForTimeout(150);
  assert.equal(await page.locator('#word').evaluate(el=>el.clientHeight),height);
});

// The viewer scales a short flex slot to fill its width. A content-sized iframe
// must not shrink back to the slot's old height and hide the table/end section.
test('Word frame keeps its content height inside a scaled flex viewer',async page=>{
  await page.setViewportSize({width:430,height:873});
  const html=wordHTML.replace('padding:30px 0','padding:30px').replace('margin-top:700px','margin-top:420px');
  await install(page,'<button id=toolbar style="height:60px;font-size:16px">Word 示例</button><div data-file-preview style="width:430px;height:813px;overflow:hidden"><div id=slot style="width:430px;height:248px;display:flex;flex-direction:column;overflow:auto;transform:scale(2.0558);transform-origin:0 0"><iframe id=word style="border:0;width:430px;height:248px" srcdoc="'+html.replace(/&/g,'&amp;').replace(/"/g,'&quot;')+'"></iframe></div></div>');
  await eventually(page,()=>{const f=document.querySelector('#word');return f.clientHeight>=539 && f.contentDocument.querySelector('#last').getBoundingClientRect().bottom<f.contentWindow.innerHeight;},'flex viewer shrank Word frame and clipped its final section');
  const v=await page.evaluate(()=>{const f=document.querySelector('#word'),slot=document.querySelector('#slot'),end=f.contentDocument.querySelector('#last').getBoundingClientRect();slot.scrollTop=Math.ceil(end.bottom-slot.clientHeight)+1;const fr=f.getBoundingClientRect(),sr=slot.getBoundingClientRect(),scale=fr.height/f.clientHeight;return{height:f.clientHeight,scroll:slot.scrollTop,lastTop:fr.top+end.top*scale,lastBottom:fr.top+end.bottom*scale,slotTop:sr.top,slotBottom:sr.bottom,scale:slot.style.transform,font:getComputedStyle(document.querySelector('#toolbar')).fontSize};});
  assert.ok(v.height>=539 && v.scroll>0 && v.lastTop>=v.slotTop-1 && v.lastBottom<=v.slotBottom+1,JSON.stringify(v));
  assert.equal(v.scale,'scale(2.0558)');assert.equal(v.font,'16px');
});

test('Word container activates fitting with the shipped compatibility script',async page=>{
  await page.setViewportSize({width:430,height:873});
  await page.addInitScript({content:menuScript});
  const html=wordHTML.replace('padding:30px 0','padding:30px');
  await install(page,'<button id=toolbar style="font-size:16px">Word 示例</button><div class=docx-container style="width:390px;height:760px;overflow:auto"><iframe id=word style="border:0;width:884px;height:248px" srcdoc="'+html.replace(/&/g,'&amp;').replace(/"/g,'&quot;')+'"></iframe></div>');
  await eventually(page,()=>{const f=document.querySelector('#word'),p=f.contentDocument.querySelector('#last');return p && Math.abs(f.clientWidth-390)<1 && f.clientHeight>=487 && p.getBoundingClientRect().bottom<f.contentWindow.innerHeight;},'production Word container did not activate content-sized fitting');
  assert.equal(await page.locator('#toolbar').evaluate(el=>getComputedStyle(el).fontSize),'16px');
});

// WebKit can report fitted DOM boxes but paint a second, smaller scale.
// Decode the screenshot in a canvas so the test needs no PNG dependency.
async function paintedWord(page) {
  const png=await page.screenshot();
  return page.evaluate(async data=>{
    const image=new Image(); image.src='data:image/png;base64,'+data; await image.decode();
    const canvas=document.createElement('canvas'); canvas.width=image.width; canvas.height=image.height;
    const ctx=canvas.getContext('2d'); ctx.drawImage(image,0,0);
    const pixels=ctx.getImageData(0,0,image.width,image.height).data;
    const colors={gray:0xaaaaaa,paper:0xffeeee,table:0x00ffff,end:0x00ff00};
    const boxes={};
    for(const [key,color] of Object.entries(colors)) {
      let left=image.width,right=-1,top=image.height,bottom=-1;
      for(let i=0;i<pixels.length;i+=4) {
        if(((pixels[i]<<16)|(pixels[i+1]<<8)|pixels[i+2])!==color) continue;
        const x=(i/4)%image.width,y=Math.floor(i/4/image.width);
        left=Math.min(left,x);right=Math.max(right,x);top=Math.min(top,y);bottom=Math.max(bottom,y);
      }
      boxes[key]={left,right,top,bottom,width:right-left+1};
    }
    return boxes;
  },png.toString('base64'));
}

for(const zoomed of [false,true]) for(const overflow of ['hidden','auto','scroll']) test(
  'direct Word paints full paper, table and final margin '+(zoomed?'with desktop zoom':'at phone width')+' (overflow: '+overflow+')',async page=>{
  await page.setViewportSize({width:430,height:873});
  await page.addInitScript({content:menuScript});
  await install(page,`<iframe id=measure style="position:absolute;left:-9999px;width:600px;min-width:600px;height:646px;border:0"></iframe>
    <div data-file-preview style="position:fixed;top:60px;width:100%;height:813px;overflow:hidden">
      <button id=toolbar style="height:68px;font-size:16px">Word 示例</button>
      <div id=reader style="margin:4px;width:calc(100% - 8px);height:730px;overflow:${overflow}">
        <div id=slot style="${zoomed?'zoom:0.481735;width:876px;height:499px;':'width:100%;height:730px;'}overflow:${overflow}">
          <iframe id=word scrolling=no style="display:block;border:0;width:876px;${zoomed?'min-width:876px;':''}height:499px;max-height:499px"></iframe>
        </div>
      </div>
    </div>`);
  const html=wordHTML.replace('padding:30px 0','padding:30px 30px 0;background:#aaa').replace('flex:none','flex:none;background:#fee;margin-bottom:30px')
    .replace('margin-top:700px','margin-top:136px;background:lime')
    .replace('<p id=last','<table style="margin-top:360px;background:cyan"><tr><td id=table>三、示例表格</td></tr></table><p id=last').replace('Last paragraph','四、结尾');
  await page.evaluate(markup=>{
    const m=document.querySelector('#measure').contentDocument;
    m.open();m.write('<section class=docx>measure</section>');m.close();
    const d=document.querySelector('#word').contentDocument;
    d.open();d.write(markup);d.close();
  },html);
  await eventually(page,()=>{
    const f=document.querySelector('#word'),d=f.contentDocument;
    return d.querySelector('#last') && f.getBoundingClientRect().height>490 && d.querySelector('.muse-shell-document');
  },'Word did not lay out');
  const pixels=await paintedWord(page);
  assert.ok(pixels.gray.width>=420 && pixels.paper.width>=390 && pixels.paper.right<=425 && pixels.paper.left>=4 &&
    pixels.gray.bottom-pixels.paper.bottom>=12 && pixels.table.width>30 && pixels.end.width>30 &&
    pixels.end.top>pixels.table.bottom && pixels.end.bottom<pixels.paper.bottom,JSON.stringify(pixels));
  const info=await page.evaluate(()=>{
    const f=document.querySelector('#word'),m=document.querySelector('#measure'),d=f.contentDocument;
    return {height:f.contentWindow.innerHeight,wrapper:d.querySelector('.docx-wrapper').getBoundingClientRect().bottom,
      measure:[m.clientWidth,m.clientHeight],toolbar:document.querySelector('#toolbar').getBoundingClientRect().height};
  });
  assert.ok(Math.abs(info.height-info.wrapper)<3,JSON.stringify(info));
  assert.deepEqual(info.measure,[600,646]);assert.equal(info.toolbar,68);
  await page.evaluate(markup=>{
    const d=document.querySelector('#word').contentDocument;
    const next=new DOMParser().parseFromString(markup,'text/html').querySelector('#paper');
    next.id='paper2';next.querySelector('#last').id='end2';next.querySelector('#table').id='table2';
    d.querySelector('#last').style.background='transparent';
    d.querySelector('.docx-wrapper').appendChild(next);
  },html);
  await eventually(page,()=>{
    const f=document.querySelector('#word'),d=f.contentDocument;
    if(f.getBoundingClientRect().height<1000)return false;
    const reader=document.querySelector('#reader'),slot=document.querySelector('#slot');
    slot.scrollTop=slot.scrollHeight;reader.scrollTop=reader.scrollHeight;
    return (reader.scrollTop>0 || slot.scrollTop>0) && Math.abs(f.contentWindow.innerHeight-d.querySelector('.docx-wrapper').getBoundingClientRect().bottom)<3;
  },'last page cannot be reached by scrolling');
  await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(()=>resolve(true)))));
  await page.evaluate(()=>window.dispatchEvent(new Event('resize')));
  await page.waitForTimeout(180);
  const second=await paintedWord(page);
  assert.ok(second.end.width>30 && second.end.top>second.table.bottom && second.gray.bottom-second.paper.bottom>=12,JSON.stringify(second));
  await page.evaluate(()=>{const d=document.querySelector('#word').contentDocument;d.open();d.write('<p>ordinary</p>');d.close();});
  await eventually(page,()=>document.querySelector('#word').style.maxHeight==='499px','viewer retained Word layout after document changed');
  assert.deepEqual(await page.evaluate(()=>['#slot','#reader'].map(id=>getComputedStyle(document.querySelector(id)).overflowY)),[overflow,overflow]);

  assert.equal(await page.locator('#slot').evaluate(el=>parseFloat(getComputedStyle(el).zoom)<0.49),zoomed);
});

test('Word frame flex ownership ends when its document becomes ordinary content',async page=>{
  await page.setViewportSize({width:430,height:873});
  await install(page,'<div data-file-preview style="width:430px"><div style="height:248px;display:flex;flex-direction:column;overflow:auto"><iframe id=word style="border:0;width:430px;height:248px;flex-shrink:0.6!important" srcdoc="'+wordHTML.replace(/&/g,'&amp;').replace(/"/g,'&quot;')+'"></iframe></div></div>');
  await eventually(page,()=>document.querySelector('#word').clientHeight>=617,'Word frame did not keep its content height');
  await page.locator('#word').evaluate(f=>{f.contentDocument.open();f.contentDocument.write('<p>Ordinary content</p>');f.contentDocument.close();});
  await eventually(page,()=>{const s=document.querySelector('#word').style;return s.getPropertyValue('flex-shrink')==='0.6' && s.getPropertyPriority('flex-shrink')==='important';},'ordinary iframe kept Word flex ownership');
});

(async () => {
  const engine = process.env.PREVIEW_BROWSER || 'webkit';
  const browser = await playwright[engine].launch({headless:true});
  let failures = 0;
  try {
    for (const t of tests) {
      const page = await browser.newPage({viewport:{width:390,height:844}});
      page.previewErrors = [];
      try {
        await t.body(page);
        assert.deepEqual(page.previewErrors, [], 'script raised browser errors');
        console.log('PASS ' + t.name);
      } catch (error) {
        failures++;
        console.error('FAIL ' + t.name + ': ' + error.message);
      } finally { await page.close(); }
    }
  } finally { await browser.close(); }
  console.log((tests.length-failures) + '/' + tests.length + ' passed (' + engine + ')');
  process.exitCode = failures ? 1 : 0;
})().catch(error => { console.error(error); process.exitCode=1; });
