const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { chromium, webkit } = require('playwright');
const browserEngine = process.env.SETTINGS_PANEL_TEST_ENGINE === 'chromium' ? chromium : webkit;
const source = name => fs.readFileSync(path.join(__dirname, '../MuseShell', name), 'utf8');
const webView = source('WebView.swift');
const menu = webView.split('let menuPointerFix = """')[1].split('"""')[0];
const settingsSource = source('SettingsPanel.swift');
const settings = webView.includes('source: SettingsPanel.script') ? settingsSource.split('static let script = #"""')[1].split('"""#')[0] : '';
const summary = settingsSource.split('static let summaryScript = #"""')[1].split('"""#')[0];
const fixture = `<div role="dialog" id="dialog" style="position:fixed;inset:10% 0;overflow:hidden">
 <section id="columns" style="display:grid;grid-template-columns:224px 496px;height:100%;min-width:720px">
  <aside style="width:224px;flex:none;display:flex;flex-direction:column"><h2>设置</h2>
   <nav style="display:flex;flex-direction:column;overflow:auto;flex:1"><div>
   <button><span>通</span><span>用</span></button>${['浏览器','连接器','钱包','安全存储','权限','消息渠道','设备','数据控制','声音和虚拟形象','帮助与支持','法律信息'].map(label=>`<button>${label}</button>`).join('')}
   </div></nav><button id="logout">退出</button></aside>
  <main style="min-width:496px;overflow:hidden"><div id="card" style="min-width:480px;width:496px"><h3>使用情况</h3><p>无法加载使用情况，请稍后重试。</p>
  <div style="display:flex;justify-content:space-between">语言<button id="right">简体中文</button></div></div>
  <div style="height:1000px"></div><button id="last">主题颜色</button></main>
 </section><button style="position:absolute;right:0;top:0" id="close">关闭</button></div>`;
(async()=>{
  const browser=await browserEngine.launch({headless:true});
  try {
    const page=await browser.newPage({viewport:{width:390,height:844}});
    const errors=[];
    page.on('pageerror', e=>errors.push(e.message));
    await page.route('https://muse.ai/**', r=>r.fulfill({contentType:'text/html; charset=utf-8',body:`<!doctype html><style>*{box-sizing:border-box}button{white-space:nowrap;min-height:36px}</style><div role=dialog id=other style="width:880px">设置登录密码</div>`}));
    await page.goto('https://muse.ai/');
    await page.evaluate(menu);
    if(settings) await page.evaluate(settings);
    const summarize=()=>page.evaluate(summary);
    async function open(markup=fixture){
      await page.evaluate(html=>{document.body.insertAdjacentHTML('beforeend',html);document.querySelector('#right').onclick=()=>window.activated=true;}, markup);
    }
    async function tap(locator){
      const point=await locator.evaluate(el=>{
        el.scrollIntoView({block:'nearest',inline:'nearest'});
        const rect=el.getBoundingClientRect();
        const x=rect.left+rect.width/2,y=rect.top+rect.height/2;
        return {x,y,hit:el.contains(document.elementFromPoint(x,y)),label:el.textContent};
      });
      assert.ok(point.hit,JSON.stringify(point));
      await page.mouse.click(point.x,point.y);
    }
    async function check(){
      await page.waitForFunction(()=>document.querySelector('#right').getBoundingClientRect().right<=innerWidth+1,null,{polling:40,timeout:1800}).catch(async()=>{
        throw new Error('settings clipped '+JSON.stringify(await page.evaluate(()=>({screen:innerWidth,right:document.querySelector('#right').getBoundingClientRect().right}))));
      });
      assert.equal(await page.locator('#other').evaluate(e=>e.offsetWidth),880);
      assert.ok(await page.locator('#dialog').evaluate(e=>e.hasAttribute('data-muse-settings')));
      const report=await summarize();
      assert.equal(report.adapted,true);
      assert.ok(report.nodes.some(node=>node.part==='data-muse-settings-body' && node.scrollWidth<=node.clientWidth+1));
      assert.ok(await page.locator('main').evaluate(e=>e.clientWidth>=innerWidth-10 && e.scrollWidth<=e.clientWidth+1));
      await page.evaluate(()=>window.activated=false);
      await tap(page.locator('#right'));
      assert.ok(await page.evaluate(()=>window.activated));
      await tap(page.locator('#last'));
      await tap(page.getByText('法律信息',{exact:true}));
      await tap(page.locator('#logout'));
      await tap(page.locator('#close'));
    }
    await open();
    await check();
    await page.locator('#dialog').evaluate(el=>el.remove());
    const centered=fixture.replace('style="position:fixed;inset:10% 0;overflow:hidden"',
      'style="position:fixed;left:50%;top:50%;width:900px;height:800px;transform:translate(-50%,-50%);margin:24px;overflow:hidden"');
    await open(centered);
    await page.waitForFunction(()=>{
      const panel=document.querySelector('#dialog').getBoundingClientRect();
      const right=document.querySelector('#right').getBoundingClientRect();
      const body=document.querySelector('main');
      return panel.left>=-1 && panel.right<=innerWidth+1 && panel.top>=-1 && panel.bottom<=innerHeight+1 &&
        right.right<=innerWidth+1 && body.clientWidth>=innerWidth-10 && body.scrollWidth<=body.clientWidth+1;
    },null,{timeout:1800,polling:40}).catch(async()=>{
      throw new Error('centered settings overflow '+JSON.stringify(await page.evaluate(()=>({
        viewport:[innerWidth,innerHeight],panel:(()=>{const r=document.querySelector('#dialog').getBoundingClientRect();return [r.left,r.top,r.right,r.bottom]})(),
        right:document.querySelector('#right').getBoundingClientRect().right,main:[document.querySelector('main').clientWidth,document.querySelector('main').scrollWidth]
      }))));
    });
    await check();
    await page.locator('#dialog').evaluate(el=>el.remove());
    await page.setViewportSize({width:430,height:873});
    const independentlyCentered=fixture.replace('style="position:fixed;inset:10% 0;overflow:hidden"',
      'style="position:fixed;left:50%;top:50%;width:430px;height:873px;translate:-50% -50%;overflow:hidden"');
    await open(independentlyCentered);
    await page.waitForFunction(()=>{
      const panel=document.querySelector('#dialog').getBoundingClientRect();
      return panel.left>=-1 && panel.right<=innerWidth+1 && panel.top>=-1 && panel.bottom<=innerHeight+1 &&
        getComputedStyle(document.querySelector('#dialog')).translate==='none';
    },null,{timeout:1800,polling:40}).catch(async()=>{
      throw new Error('independently translated settings overflow '+JSON.stringify(await page.evaluate(()=>({
        viewport:[innerWidth,innerHeight],panel:(()=>{const r=document.querySelector('#dialog').getBoundingClientRect();return [r.left,r.top,r.right,r.bottom]})(),
        translate:getComputedStyle(document.querySelector('#dialog')).translate
      }))));
    });
    await check();
    const initialReport=await summarize();
    assert.ok(initialReport.visibleDialogs.length>0);
    assert.ok(initialReport.nodes.filter(node=>node.part==='data-muse-settings').every(node=>node.clipped===false));
    for(const width of [320,430,768]){
      await page.setViewportSize({width,height:700});
      await page.evaluate(()=>document.querySelector('main').scrollTop=0);
      if(width===768) await page.waitForFunction(()=>document.querySelector('aside').offsetWidth===224,null,{timeout:1500,polling:40});
      else await check();
    }
    await page.setViewportSize({width:375,height:667});
    await page.locator('#dialog').evaluate(el=>el.remove());
    await open();
    await check();
    // A tall sidebar header is not the detail pane. The content may be replaced on every tab change.
    await page.locator('#dialog').evaluate(el=>el.remove());
    const direct=fixture.replace(/<div role="dialog"[^>]+>\s*<section[^>]+>/,
      '<div id="dialog" role="dialog" style="position:fixed;inset:0;display:flex;min-width:720px;overflow:hidden">')
      .replace('</section>', '').replace('<h2>', '<h2 style="height:72px">')
      .replace('<nav ', '<div ').replace('</nav>', '</div>');
    await open(direct);
    await check();
    const wallet=page.getByText('钱包',{exact:true});
    await wallet.evaluate(el=>el.onclick=()=>{
      document.querySelector('main').outerHTML='<main style="min-width:500px"><h2>钱包</h2><button id="balance" style="float:right">余额</button></main>';
    });
    await tap(wallet);
    await page.waitForFunction(()=>document.querySelector('main[data-muse-settings-body] #balance'),null,{timeout:1800,polling:40});
    await tap(page.locator('#balance'));
    assert.ok(await page.locator('aside button').evaluateAll(items=>items[0].offsetTop===items[2].offsetTop));
    await page.locator('#dialog').evaluate(el=>el.remove());
    await open(fixture.replace('role="dialog" ',''));
    await check();
    await page.locator('#dialog').evaluate(el=>el.remove());
    await page.waitForFunction(()=>getComputedStyle(document.getElementById('shellMenuTap')).display!=='none',null,{timeout:1500,polling:40});
    assert.deepEqual(errors,[]);
    console.log(`PASS ${browserEngine.name()} settings geometry, controls, menu, scroll, rotation, reopen, unrelated dialog`);
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
