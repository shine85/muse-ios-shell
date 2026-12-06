const fs = require('node:fs');
const path = require('node:path');
const { test, expect } = require('@playwright/test');

// Run the exact injected script, so Swift and the regression suite cannot drift.
const source = fs.readFileSync(path.join(__dirname, '../MuseShell/WebView.swift'), 'utf8');
const script = source.match(/let menuPointerFix = """\r?\n([\s\S]*?)\r?\n        """/)[1];

async function mount(page, { persistentNav = false } = {}) {
  await page.setContent(
    '<style>body { margin: 0; } header { height: 60px; }' +
    'button { min-width: 44px; min-height: 44px; }' +
    '[data-testid="hatch-chat-switcher-trigger"] { pointer-events: none; }' +
    '[data-hatch-dock] { display: none; }' +
    '[data-hatch-dock][data-state="open"] { display: flex; height: 400px; width: 280px; }</style>' +
    '<header><button data-testid="hatch-chat-switcher-trigger" aria-expanded="false">菜单</button></header>' +
    '<aside data-hatch-dock data-state="closed">' + (persistentNav ? '<nav>收藏</nav>' : '') + '</aside>' +
    '<main><button id="other">继续</button></main>'
  );
  await page.evaluate(() => {
    const trigger = document.querySelector('[data-testid="hatch-chat-switcher-trigger"]');
    const dock = document.querySelector('[data-hatch-dock]');
    window.menuClicks = 0;
    trigger.addEventListener('click', () => {
      window.menuClicks += 1;
      const open = trigger.getAttribute('aria-expanded') !== 'true';
      trigger.setAttribute('aria-expanded', String(open));
      dock.dataset.state = open ? 'open' : 'closed';
      dock.innerHTML = open ? '<nav><a href="#library">收藏</a></nav>' : '';
    });
  });
  await page.evaluate(script);
}

test('one physical tap opens and the next tap closes exactly once', async ({ page }) => {
  await mount(page);
  await page.touchscreen.tap(22, 22);
  await expect(page.locator('[data-testid="hatch-chat-switcher-trigger"]')).toHaveAttribute('aria-expanded', 'true');
  await page.waitForTimeout(850); // Let the old polling overlay settle before the second physical tap.
  await page.touchscreen.tap(22, 22);
  await expect(page.locator('[data-testid="hatch-chat-switcher-trigger"]')).toHaveAttribute('aria-expanded', 'false');
  expect(await page.evaluate(() => window.menuClicks)).toBe(2);
});

test('two immediate physical taps can open and close the menu', async ({ page }) => {
  await mount(page);
  await page.touchscreen.tap(22, 22);
  await page.touchscreen.tap(22, 22);
  const trigger = page.locator('[data-testid="hatch-chat-switcher-trigger"]');
  await expect(trigger).toHaveAttribute('aria-expanded', 'false');
  expect(await page.evaluate(() => window.menuClicks)).toBe(2);
});

test('mounted dock navigation remains available on mobile', async ({ page }) => {
  await mount(page, { persistentNav: true });
  await expect(page.locator('[data-hatch-dock]')).toBeVisible();
});

test('pages without the menu retain their top-left click target', async ({ page }) => {
  await page.setContent('<button style="width:100px;height:50px" onclick="this.textContent=\'已点击\'">登录</button>');
  await page.evaluate(script);
  await page.touchscreen.tap(22, 22);
  await expect(page.getByRole('button')).toHaveText('已点击');
});

test('a menu trigger mounted after injection still receives one tap', async ({ page }) => {
  await page.setContent('<header></header><main><button id="other">继续</button></main>');
  await page.evaluate(script);
  await expect(page.locator('#shellMenuTap')).toHaveCount(0);

  await page.evaluate(() => {
    const trigger = document.createElement('button');
    trigger.dataset.testid = 'hatch-chat-switcher-trigger';
    trigger.setAttribute('aria-expanded', 'false');
    trigger.textContent = '菜单';
    trigger.addEventListener('click', () => {
      window.menuClicks = (window.menuClicks || 0) + 1;
      trigger.setAttribute('aria-expanded', 'true');
      document.querySelector('[data-hatch-dock]').innerHTML = '<nav>旁聊</nav>';
    });
    const header = document.querySelector('header');
    header.appendChild(trigger);
    const dock = document.createElement('aside');
    dock.dataset.hatchDock = '';
    document.body.appendChild(dock);
  });

  const trigger = page.locator('[data-testid="hatch-chat-switcher-trigger"]');
  await expect(page.locator('#shellMenuTap')).toBeVisible();
  await page.touchscreen.tap(22, 22);
  await expect(trigger).toHaveAttribute('aria-expanded', 'true');
  expect(await page.evaluate(() => window.menuClicks)).toBe(1);
  await expect(page.locator('#shellMenuTap')).toBeHidden();
  await trigger.evaluate(el => el.remove());
  await page.locator('#other').evaluate(el => el.addEventListener('click', () => { el.textContent = 'continued'; }));
  await page.touchscreen.tap(22, 22);
  await expect(page.locator('#other')).toHaveText('continued');
});

test('keyboard lift stays applied after the synchronization loop repeats', async ({ page }) => {
  await page.setContent('<style>header{position:fixed;top:0;height:48px}[data-hatch-shell-composer-layer]{position:fixed;left:0;bottom:16px;height:56px;width:100%;}</style>' +
    '<header><button data-testid="hatch-chat-switcher-trigger" aria-expanded="false">聊天标题</button></header>' +
    '<div data-hatch-shell-composer-layer><textarea></textarea></div>');
  await page.evaluate(() => {
    const listeners = new Map();
    window.viewport = {
      offsetTop: 0,
      height: 550,
      addEventListener(type, callback) { listeners.set(type, callback); },
      setHeight(height) { this.height = height; if (listeners.has('resize')) listeners.get('resize')(); },
    };
    Object.defineProperty(window, 'visualViewport', { configurable: true, get: () => window.viewport });
  });
  await page.evaluate(script);
  await page.waitForTimeout(50);
  const initial = await page.evaluate(() => getComputedStyle(document.querySelector('[data-hatch-shell-composer-layer]')).bottom);
  await page.waitForTimeout(900);
  const later = await page.evaluate(() => getComputedStyle(document.querySelector('[data-hatch-shell-composer-layer]')).bottom);
  expect(later).toBe(initial);
  await page.evaluate(() => { window.viewport.setHeight(document.documentElement.clientHeight); });
  await page.waitForTimeout(900);
  await expect.poll(() => page.evaluate(() => getComputedStyle(document.querySelector('[data-hatch-shell-composer-layer]')).bottom)).toBe('16px');
  await expect(page.locator('header')).toBeVisible();
});
