const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

const source = fs.readFileSync(path.join(__dirname, '../MuseShell/WebView.swift'), 'utf8');
const script = source.match(/let menuPointerFix = """\r?\n([\s\S]*?)\r?\n        """/)[1];
let frameServers = [];
let frameOrigins = [];

test.beforeAll(async () => {
  for (let index = 0; index < 2; index++) {
    const server = http.createServer((request, response) => {
      response.writeHead(200, { 'Content-Type': 'text/html' });
      response.end('<!doctype html><title>Local frame fixture</title><main>Document</main>');
    });
    await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
    frameServers.push(server);
    frameOrigins.push(`http://127.0.0.1:${server.address().port}`);
  }
});

test.afterAll(async () => {
  await Promise.all(frameServers.map(server => new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()))));
});

test('main and popup web views use WebKit mobile profile without a spoofed user agent', () => {
  expect(source).toContain('config.defaultWebpagePreferences.preferredContentMode = .mobile');
  expect(source.indexOf('config.defaultWebpagePreferences.preferredContentMode = .mobile'))
    .toBeLessThan(source.indexOf('let webView = WKWebView(frame: .zero, configuration: config)'));
  expect(source).not.toContain('customUserAgent =');
  expect(source).not.toContain('iPhone OS 17_0');
  expect(source).toContain('config.applicationNameForUserAgent = "Version/16.2 " + systemApplicationName + " Safari/604.1"');
});

async function mount(page) {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.setContent(`
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
      * { box-sizing: border-box; }
      body { margin: 0; }
      #preview { width: 280px; height: 700px; overflow: auto; border: 1px solid; }
      #wide { width: 900px; }
      table { width: 800px; }
      td { min-width: 200px; }
      pre { width: 700px; }
    </style>
    <main id="preview" class="file-preview">
      <article id="wide" class="muse-preview">
        <table><tbody><tr><td>one</td><td>two</td><td>three</td><td>four</td></tr></tbody></table>
        <pre>one very long unbroken source line that should remain readable on a narrow screen</pre>
        <video width="640" height="360" controls></video>
        <iframe width="900" height="600" title="embedded document"></iframe>
      </article>
    </main>`);
  await page.evaluate(script);
  await expect(page.locator('#preview')).toHaveClass(/shell-responsive-preview/);
  await expect.poll(() => page.locator('table').evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(278);
}

test('chat content is not changed by preview fitting', async ({ page }) => {
  await page.setContent('<style>pre{width:700px}</style><main class="chat"><pre>keep original layout</pre></main>');
  await page.evaluate(script);
  expect(await page.locator('pre').evaluate(el => el.getBoundingClientRect().width)).toBe(700);
});

test('unmarked inline embeds do not turn the whole chat into a preview root', async ({ page }) => {
  await page.setContent('<style>body{margin:0}main{width:390px}pre{width:700px}iframe{width:900px;height:600px}</style><main class="chat"><article class="message"><pre>keep chat text layout</pre><iframe title="message attachment"></iframe></article></main>');
  await page.evaluate(script);
  expect(await page.locator('body').evaluate(el => el.classList.contains('shell-responsive-preview'))).toBe(false);
  expect(await page.locator('main').evaluate(el => el.classList.contains('shell-responsive-preview'))).toBe(false);
  expect(await page.locator('pre').evaluate(el => el.getBoundingClientRect().width)).toBe(700);
  await expect(page.locator('iframe')).toHaveClass(/shell-preview-media/);
  const frame = await page.locator('iframe').evaluate(el => {
    const rect = el.getBoundingClientRect();
    return { width: rect.width, height: rect.height, ratio: rect.width / rect.height, parentWidth: el.parentElement.clientWidth };
  });
  expect(frame.width).toBeLessThanOrEqual(frame.parentWidth);
  expect(frame.ratio).toBeCloseTo(900 / 600, 2);
});

test('dialog iframe uses the dialog as its responsive root', async ({ page }) => {
  await page.setContent('<style>[role=dialog]{width:280px;height:600px}iframe{width:900px;height:600px}</style><main class="chat"><section role="dialog"><div><iframe title="file preview"></iframe></div></section></main>');
  await page.evaluate(script);
  const dialog = page.locator('[role="dialog"]');
  await expect(dialog).toHaveClass(/shell-responsive-preview/);
  expect(await page.locator('body').evaluate(el => el.classList.contains('shell-responsive-preview'))).toBe(false);
  await expect.poll(() => page.locator('iframe').evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(284);
});

test('wide preview content stays inside its own narrow scroll container', async ({ page }) => {
  await mount(page);
  const result = await page.evaluate(() => {
    const preview = document.querySelector('#preview');
    const table = document.querySelector('table');
    const pre = document.querySelector('pre');
    const video = document.querySelector('video');
    const frame = document.querySelector('iframe');
    return {
      pageWidth: document.documentElement.scrollWidth,
      viewportWidth: document.documentElement.clientWidth,
      previewWidth: preview.clientWidth,
      tableWidth: table.getBoundingClientRect().width,
      tableScrollWidth: table.scrollWidth,
      tableClientWidth: table.clientWidth,
      preWidth: pre.getBoundingClientRect().width,
      preWrap: getComputedStyle(pre).whiteSpace,
      videoWidth: video.getBoundingClientRect().width,
      videoHeight: video.getBoundingClientRect().height,
      frameWidth: frame.getBoundingClientRect().width,
      frameHeight: frame.getBoundingClientRect().height,
      frameTransform: getComputedStyle(frame).transform,
    };
  });

  expect(result.pageWidth).toBeLessThanOrEqual(result.viewportWidth);
  expect(result.tableWidth).toBeLessThanOrEqual(result.previewWidth);
  expect(result.tableScrollWidth).toBeGreaterThan(result.tableClientWidth);
  expect(result.preWidth).toBeLessThanOrEqual(result.previewWidth);
  expect(result.preWrap).toBe('pre-wrap');
  expect(result.videoWidth).toBeLessThanOrEqual(result.previewWidth);
  expect(result.videoHeight / result.videoWidth).toBeCloseTo(360 / 640, 1);
  expect(result.frameWidth).toBeLessThanOrEqual(result.previewWidth);
  expect(result.frameHeight / result.frameWidth).toBeCloseTo(600 / 900, 2);
  expect(result.frameTransform).toBe('none');
});

test('preview responds to container resize without waiting for a timer', async ({ page }) => {
  await mount(page);
  const widths = await page.evaluate(() => {
    const preview = document.querySelector('#preview');
    const video = document.querySelector('video');
    const frame = document.querySelector('iframe');
    const before = [video.getBoundingClientRect().width, frame.getBoundingClientRect().width];
    preview.style.width = '180px';
    return new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve({
      before,
      after: [video.getBoundingClientRect().width, frame.getBoundingClientRect().width],
      preview: preview.clientWidth,
    }))));
  });

  expect(widths.after[0]).toBeLessThanOrEqual(widths.preview);
  expect(widths.after[1]).toBeLessThanOrEqual(widths.preview);
  expect(widths.after[0]).toBeLessThan(widths.before[0]);
  expect(widths.after[1]).toBeLessThan(widths.before[1]);
});

test('preview initialization does not depend on a rendering frame being delivered', async ({ page }) => {
  await page.evaluate(() => { window.requestAnimationFrame = () => 1; });
  await mount(page);
  await expect(page.locator('iframe')).toHaveCSS('max-width', '100%');
});

test('static previews stop writing attributes after their initial fit', async ({ page }) => {
  await mount(page);
  await page.waitForTimeout(100);
  const mutations = await page.evaluate(() => new Promise(resolve => {
    let count = 0;
    const observer = new MutationObserver(records => { count += records.length; });
    observer.observe(document.querySelector('#preview'), {
      subtree: true,
      attributes: true,
      attributeFilter: ['class', 'style'],
    });
    setTimeout(() => { observer.disconnect(); resolve(count); }, 250);
  }));
  expect(mutations).toBe(0);
});

test('fixed document pages fit proportionally and refit after the preview narrows', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}.viewport{width:280px;height:600px;overflow:hidden}.docx{width:794px;height:1123px;padding:96px;box-sizing:border-box}#end{margin-left:450px;white-space:nowrap}</style><main class="file-preview"><div class="viewport"><section class="docx"><p>Document page</p><span id="end">RIGHT EDGE CONTENT</span></section></div></main>');
  await page.evaluate(script);
  await expect(page.locator('.file-preview')).toHaveClass(/shell-responsive-preview/);
  const dimensions = () => page.locator('.viewport').evaluate(view => {
    const page = view.querySelector('.docx').getBoundingClientRect();
    return { width: page.width, height: page.height, endRight: view.querySelector('#end').getBoundingClientRect().right, viewRight: view.getBoundingClientRect().right };
  });
  await expect.poll(async () => (await dimensions()).width).toBeLessThanOrEqual(280);
  let result = await dimensions();
  expect(result.width / result.height).toBeCloseTo(794 / 1123, 3);
  expect(result.endRight).toBeLessThanOrEqual(result.viewRight);
  await page.locator('.file-preview').evaluate(el => { el.style.width = '180px'; });
  await expect.poll(async () => (await dimensions()).width).toBeLessThanOrEqual(180);
  result = await dimensions();
  expect(result.width / result.height).toBeCloseTo(794 / 1123, 3);
});

test('fixed pages respond to explicit container changes before resize observers fire', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}.viewport{width:280px;height:600px;overflow:hidden}.docx{width:794px;height:1123px}</style><main class="file-preview"><div class="viewport"><section class="docx">Document</section></div></main>');
  await page.evaluate(() => {
    window.ResizeObserver = class { observe() {} unobserve() {} disconnect() {} };
    window.requestAnimationFrame = () => 1;
  });
  await page.evaluate(script);
  await expect.poll(() => page.locator('.docx').evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(280);
  await page.locator('.file-preview').evaluate(el => { el.style.width = '180px'; });
  await expect.poll(() => page.locator('.docx').evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(180);
  await page.locator('.viewport').evaluate(el => { el.style.width = '120px'; });
  await expect.poll(() => page.locator('.docx').evaluate(el => el.getBoundingClientRect().width)).toBeCloseTo(120, 3);
});

test('viewer zoom restores page spacing and the original host scrolling', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}.viewport{width:280px;height:600px;overflow:auto}.docx{width:794px;height:1123px;box-sizing:border-box}</style><main class="file-preview"><div class="viewport"><section class="docx" style="margin-bottom:24px!important;transform-origin:center center">First page</section><section class="docx" style="margin-bottom:24px!important">Second page</section></div></main>');
  await page.evaluate(script);
  await expect.poll(() => page.locator('.docx').first().evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(280);
  const initial = await page.locator('.docx').first().boundingBox();
  expect(initial.x).toBeGreaterThanOrEqual(0);
  expect(initial.x + initial.width).toBeLessThanOrEqual(280.1);
  await page.locator('.docx').evaluateAll(pages => pages.forEach(el => { el.style.transform = 'scale(0.75)'; }));
  await expect.poll(() => page.locator('.viewport').evaluate(el => getComputedStyle(el).overflowX)).toBe('auto');
  const result = await page.locator('.docx').evaluateAll(pages => pages.map(el => ({
    transform: el.style.transform,
    margin: el.style.marginBottom,
    priority: el.style.getPropertyPriority('margin-bottom'),
    origin: getComputedStyle(el).transformOrigin,
    top: el.getBoundingClientRect().top,
    bottom: el.getBoundingClientRect().bottom,
  })));
  expect(result[0].transform).toBe('scale(0.75)');
  expect(result[0].margin).toBe('24px');
  expect(result[0].priority).toBe('important');
  expect(result[0].origin).toBe('397px 561.5px');
  expect(result[1].top).toBeGreaterThanOrEqual(result[0].bottom);
});

test('fixed pages fit inside a centered padded host and follow its own resize', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}.viewport{width:280px;height:600px;box-sizing:border-box;padding:30px;overflow:hidden;display:flex;flex-direction:column;align-items:center}.docx{width:794px;height:1123px;flex-shrink:0;box-sizing:border-box}</style><main class="file-preview"><div class="viewport"><section class="docx" style="transform-origin:center center!important">First page</section><section class="docx">Second page</section></div></main>');
  await page.evaluate(script);
  const geometry = () => page.locator('.viewport').evaluate(host => {
    const pages = host.querySelectorAll('.docx');
    const first = pages[0].getBoundingClientRect();
    const second = pages[1].getBoundingClientRect();
    const box = host.getBoundingClientRect();
    return { left: first.left - box.left, right: first.right - box.left, width: first.width, height: first.height, secondTop: second.top, bottom: first.bottom };
  });
  await expect.poll(async () => (await geometry()).right).toBeLessThanOrEqual(250.1);
  let result = await geometry();
  expect(result.left).toBeGreaterThanOrEqual(29.9);
  expect(result.width / result.height).toBeCloseTo(794 / 1123, 3);
  expect(result.secondTop).toBeGreaterThanOrEqual(result.bottom - 0.1);
  await page.locator('.viewport').evaluate(el => { el.style.width = '180px'; });
  await expect.poll(async () => (await geometry()).right).toBeLessThanOrEqual(150.1);
  result = await geometry();
  expect(result.left).toBeGreaterThanOrEqual(29.9);
  expect(result.width).toBeCloseTo(120, 1);
});

test('viewer spacing changes are preserved when automatic fitting yields ownership', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}.viewport{width:280px;height:600px;overflow:auto}.docx{width:794px;height:1123px}</style><main class="file-preview"><div class="viewport"><section class="docx">Page</section></div></main>');
  await page.evaluate(script);
  await expect.poll(() => page.locator('.docx').evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(280);
  await page.locator('.docx').evaluate(el => {
    el.style.transform = 'scale(0.8)';
    el.style.setProperty('margin-bottom', '40px', 'important');
  });
  await expect.poll(() => page.locator('.viewport').evaluate(el => getComputedStyle(el).overflowX)).toBe('auto');
  await expect(page.locator('.docx')).toHaveCSS('margin-bottom', '40px');
  expect(await page.locator('.docx').evaluate(el => el.style.transform)).toBe('scale(0.8)');
});

test('virtualized editor rows keep their original line layout', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:500px}.monaco-editor{width:280px;height:300px;overflow:hidden;position:relative}.view-line{position:absolute;width:260px;font:16px/20px monospace;white-space:pre}.first{top:0}.second{top:20px}</style><main class="file-preview"><div class="monaco-editor"><div class="view-line first">one very long source line that should wrap to several readable display rows without overlapping the second line</div><div class="view-line second">SECOND SOURCE LINE</div></div></main>');
  await page.evaluate(script);
  await expect(page.locator('.file-preview')).toHaveClass(/shell-responsive-preview/);
  const result = await page.evaluate(() => ({ firstBottom: document.querySelector('.first').getBoundingClientRect().bottom, secondTop: document.querySelector('.second').getBoundingClientRect().top, wrap: getComputedStyle(document.querySelector('.first')).whiteSpace }));
  expect(result.wrap).toBe('pre');
  expect(result.firstBottom).toBeLessThanOrEqual(result.secondTop);
});

test('inline iframe dimensions retain the original ratio and fit the parent', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}</style><main class="file-preview"><iframe style="width:900px;height:600px" title="inline document"></iframe></main>');
  await page.evaluate(script);
  await expect(page.locator('.file-preview')).toHaveClass(/shell-responsive-preview/);
  await page.waitForTimeout(80);
  const dimensions = await page.locator('iframe').evaluate(el => ({ width: el.getBoundingClientRect().width, height: el.getBoundingClientRect().height }));
  expect(dimensions.width).toBeLessThanOrEqual(280);
  expect(dimensions.width / dimensions.height).toBeCloseTo(1.5, 2);
});

test('same-origin iframe media retains its declared aspect ratio', async ({ page }) => {
  await page.setContent('<style>body{margin:0}.file-preview{width:280px;height:600px}</style><main class="file-preview"><iframe width="900" height="600" title="document"></iframe></main>');
  await page.locator('iframe').evaluate(el => {
    const image = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="800"></svg>');
    el.srcdoc = '<style>body{margin:0}</style><img width="1200" height="800" src="' + image + '">';
  });
  await page.evaluate(script);
  await expect.poll(() => page.locator('iframe').evaluate(el => !!el.contentDocument.getElementById('shellChildPreviewCss'))).toBe(true);
  const dimensions = await page.locator('iframe').evaluate(el => { const rect = el.contentDocument.querySelector('img').getBoundingClientRect(); return { width: rect.width, height: rect.height }; });
  expect(dimensions.width).toBeLessThanOrEqual(280);
  expect(dimensions.width / dimensions.height).toBeCloseTo(1.5, 2);
});

test('landscape viewport resize refits the preview without page overflow', async ({ page }) => {
  await mount(page);
  await page.setViewportSize({ width: 844, height: 390 });
  await expect.poll(() => page.locator('video').evaluate(el => el.getBoundingClientRect().width)).toBeLessThanOrEqual(278);
  const widths = await page.evaluate(() => ({
    page: document.documentElement.scrollWidth,
    viewport: document.documentElement.clientWidth,
    frame: document.querySelector('iframe').getBoundingClientRect().width,
    root: document.querySelector('#preview').clientWidth,
  }));
  expect(widths.page).toBeLessThanOrEqual(widths.viewport);
  expect(widths.frame).toBeLessThanOrEqual(widths.root);
});

test('content added after the initial preview pass receives the same responsive rules', async ({ page }) => {
  await mount(page);
  const width = await page.evaluate(() => {
    const image = document.createElement('img');
    image.width = 1200;
    image.height = 800;
    image.src = 'data:image/gif;base64,R0lGODlhAQABAAD/ACwAAAAAAQABAAACADs=';
    document.querySelector('#preview').append(image);
    return new Promise(resolve => requestAnimationFrame(() => resolve(image.getBoundingClientRect().width)));
  });

  expect(width).toBeLessThanOrEqual(280);
});

test('cross-origin frames and PDF URLs retain their own layout while the outer box fits', async ({ page }) => {
  await page.goto(frameOrigins[0]);
  await page.setContent(`
    <style>#preview{width:280px;height:600px}.file-preview{width:900px;height:900px}iframe{width:850px;height:500px;aspect-ratio:17/10}</style>
    <main id="preview" class="file-preview"><iframe id="external" width="850" height="500" src="${frameOrigins[1]}/document" title="external preview"></iframe></main>`);
  await page.evaluate(script);
  const frame = page.locator('#external');
  await expect(frame).toHaveCSS('max-width', '100%');
  expect(await frame.evaluate(el => getComputedStyle(el).transform)).toBe('none');
  expect(await frame.evaluate(el => el.contentDocument)).toBeNull();
  const crossOriginDocument = page.frames().find(child => child.url() === frameOrigins[1] + '/document');
  expect(crossOriginDocument).toBeTruthy();
  expect(await crossOriginDocument.locator('#shellChildPreviewCss').count()).toBe(0);
  await expect(frame).toHaveJSProperty('style.aspectRatio', '850 / 500');
  await frame.evaluate(el => { el.src = 'data:application/pdf,%25PDF-1.4'; });
  await page.waitForTimeout(50);
  expect(await frame.evaluate(el => getComputedStyle(el).transform)).toBe('none');
  await expect(frame).toHaveJSProperty('style.aspectRatio', '850 / 500');
  expect(await frame.evaluate(el => el.style.width)).toBe('');
  expect(await frame.evaluate(el => el.style.height)).toBe('');
});

test('same-origin iframe adapts after its document loads', async ({ page }) => {
  await page.setContent('<style>#preview{width:280px;height:600px}.file-preview{width:900px;height:600px}iframe{width:900px;height:600px}</style><main id="preview" class="file-preview"><iframe id="embedded"></iframe></main>');
  await page.evaluate(script);
  const frame = page.locator('#embedded');
  await frame.evaluate(el => { el.srcdoc = '<meta name="viewport" content="width=device-width"><table style="width:800px"><tr><td>wide</td></tr></table>'; });
  await expect.poll(() => frame.evaluate(el => el.contentDocument.querySelector('style#shellChildPreviewCss') !== null)).toBe(true);
  expect(await frame.evaluate(el => el.contentDocument.querySelector('table').getBoundingClientRect().width)).toBeLessThanOrEqual(280);
});
