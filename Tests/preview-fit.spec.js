const fs = require('node:fs');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

const source = fs.readFileSync(path.join(__dirname, '../MuseShell/WebView.swift'), 'utf8');
const script = source.match(/let menuPointerFix = """\r?\n([\s\S]*?)\r?\n        """/)[1];

test('main and popup web views use WebKit mobile profile without a spoofed user agent', () => {
  expect(source).toContain('config.defaultWebpagePreferences.preferredContentMode = .mobile');
  expect(source.indexOf('config.defaultWebpagePreferences.preferredContentMode = .mobile'))
    .toBeLessThan(source.indexOf('let webView = WKWebView(frame: .zero, configuration: config)'));
  expect(source).not.toContain('customUserAgent =');
  expect(source).not.toContain('iPhone OS 17_0');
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

test('PDF and cross-origin frames keep their native inner layout while fitting the preview box', async ({ page }) => {
  await page.setContent(`
    <style>#preview{width:280px;height:600px}.file-preview{width:900px;height:900px}iframe{width:850px;height:500px;aspect-ratio:17/10}</style>
    <main id="preview" class="file-preview"><iframe id="external" width="850" height="500" src="https://example.com/" title="external preview"></iframe></main>`);
  await page.evaluate(script);
  const frame = page.locator('#external');
  await expect(frame).toHaveCSS('max-width', '100%');
  expect(await frame.evaluate(el => getComputedStyle(el).transform)).toBe('none');
  expect(await frame.evaluate(el => el.contentDocument)).toBeNull();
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
