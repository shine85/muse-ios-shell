import Foundation

/// 仅适配主页面的设置双栏，保留网站的按钮、事件与焦点顺序。
enum SettingsPanel {
    static let summaryScript = #"""
    (function () {
      const dialogs = 'dialog[open],[role="dialog"],[aria-modal="true"],[data-slot="dialog-content"],[data-slot="sheet-content"],[data-slot="drawer-content"]';
      function geometry(el, part) {
        const rect = el.getBoundingClientRect();
        return {
          part: part,
          left: Math.round(rect.left), top: Math.round(rect.top),
          right: Math.round(rect.right), bottom: Math.round(rect.bottom),
          width: Math.round(rect.width), height: Math.round(rect.height),
          clientWidth: el.clientWidth, scrollWidth: el.scrollWidth,
          clientHeight: el.clientHeight, scrollHeight: el.scrollHeight,
          position: getComputedStyle(el).position,
          transform: getComputedStyle(el).transform,
          translate: getComputedStyle(el).translate,
          clipped: rect.left < -1 || rect.top < -1 || rect.right > innerWidth + 1 || rect.bottom > innerHeight + 1,
          viewportWidth: innerWidth, viewportHeight: innerHeight
        };
      }
      const names = ['data-muse-settings','data-muse-settings-wrap','data-muse-settings-row','data-muse-settings-nav','data-muse-settings-body'];
      const nodes = [];
      for (const name of names) {
        for (const el of document.querySelectorAll('[' + name + ']')) {
          if (nodes.length >= 12) break;
          nodes.push(geometry(el, name));
        }
      }
      const visibleDialogs = Array.from(document.querySelectorAll(dialogs))
        .filter(el => el.getClientRects().length)
        .slice(0, 4)
        .map(el => geometry(el, 'dialog'));
      const viewport = window.visualViewport;
      return {
        viewport: { width: innerWidth, height: innerHeight,
          visualWidth: viewport ? Math.round(viewport.width) : null,
          visualHeight: viewport ? Math.round(viewport.height) : null,
          scale: viewport ? viewport.scale : null },
        adapted: document.querySelector('[data-muse-settings]') !== null,
        nodes: nodes,
        visibleDialogs: visibleDialogs
      };
    })()
    """#

    static let script = #"""
    (function () {
      if (location.origin !== 'https://muse.ai' || window.top !== window || document.getElementById('muse-settings-css')) return;
      const dialogs = 'dialog[open],[role="dialog"],[aria-modal="true"],[data-slot="dialog-content"],[data-slot="sheet-content"],[data-slot="drawer-content"]';
      const style = document.createElement('style');
      style.id = 'muse-settings-css';
      style.textContent = `
        @media (max-width: 740px) {
          html:has([data-muse-settings-row]) #shellMenuTap { display:none!important }
          [data-muse-settings], [data-muse-settings-wrap], [data-muse-settings-row],
          [data-muse-settings-nav], [data-muse-settings-body] {
            box-sizing:border-box!important; min-width:0!important; max-width:100%!important;
          }
          [data-muse-settings] {
            position:fixed!important; inset:0!important; width:auto!important; height:auto!important;
            max-width:100vw!important; max-height:100dvh!important; margin:0!important;
            transform:none!important; translate:none!important; overflow:auto!important;
          }
          [data-muse-settings-wrap], [data-muse-settings-row], [data-muse-settings-nav], [data-muse-settings-body] {
            width:100%!important; min-height:0!important;
          }
          [data-muse-settings-row] {
            display:flex!important; flex-direction:column!important; overflow:auto!important;
          }
          [data-muse-settings-nav] {
            display:block!important; flex:0 0 auto!important; height:auto!important;
            max-height:min(28dvh,180px)!important; overflow:auto!important;
            border-inline-end:none!important; border-bottom:1px solid rgba(128,128,128,.25);
          }
          [data-muse-settings-list], [data-muse-settings-nav][data-muse-settings-list] {
            min-width:0!important; width:100%!important;
            display:flex!important; flex-direction:row!important; flex-wrap:nowrap!important;
            height:auto!important; max-width:100%!important; overflow-x:auto!important;
          }
          [data-muse-settings-list] > * { flex:none!important; width:auto!important }
          [data-muse-settings-nav] :is(button,a,li,[role="tab"],[role="button"]) {
            flex:none!important; width:auto!important; min-height:40px; white-space:nowrap!important;
          }
          [data-muse-settings-body] {
            flex:1 1 auto!important; height:auto!important; overflow:auto!important; overflow-wrap:anywhere;
          }
          [data-muse-settings-body] :is(div,main,section,article,form,fieldset,[role="tabpanel"]) {
            box-sizing:border-box!important; min-width:0!important; max-width:100%!important;
          }
        }`;
      document.documentElement.appendChild(style);
      let marked = new Map();
      function mark(el, part, next) {
        const key = 'data-muse-settings' + part;
        if (!next.has(el)) next.set(el,new Set());
        next.get(el).add(key);
        if (!el.hasAttribute(key)) el.setAttribute(key,'');
      }
      function identify(dialog, next) {
        if (!dialog.getClientRects().length) return;
        const labels = new Map();
        const walker = document.createTreeWalker(dialog, NodeFilter.SHOW_TEXT);
        for (let text = walker.nextNode(); text; text = walker.nextNode()) {
          const label = text.data.trim().toLowerCase();
          if (!/^(通用|general|浏览器|browser|连接器|connectors|钱包|wallet|安全存储|secure storage|权限|permissions|消息渠道|message channels|设备|devices|数据控制|data controls|声音和虚拟形象|voice and appearance)$/.test(label)) continue;
          const item = text.parentElement;
          if (item.getClientRects().length && !labels.has(label)) labels.set(label,item);
        }
        // 标签可能被 Muse 的图标/高亮组件拆成多个文本节点；按完整交互项文本再识别一次。
        for (const item of dialog.querySelectorAll('button,a,[role="tab"],[role="button"]')) {
          const label = item.textContent.trim().toLowerCase();
          if (/^(通用|general|浏览器|browser|连接器|connectors|钱包|wallet|安全存储|secure storage|权限|permissions|消息渠道|message channels|设备|devices|数据控制|data controls|声音和虚拟形象|voice and appearance)$/.test(label) && !labels.has(label))
            labels.set(label,item);
        }
        const first = labels.get('通用') || labels.get('general');
        const settingsNavigationLabels = ['通用','general','浏览器','browser','连接器','connectors','钱包','wallet','安全存储','secure storage','权限','permissions','消息渠道','message channels','设备','devices','数据控制','data controls','声音和虚拟形象','voice and appearance'];
        const navigationCount = settingsNavigationLabels.filter(label => labels.has(label)).length;
        if (!first || navigationCount < 3) return;
        let list = first;
        while (list !== dialog && !Array.from(labels.values()).every(el => list.contains(el))) list = list.parentElement;
        // 只选左右并排的两栏。适配后已改为上下布局，切换菜单时沿用原来的栏容器。
        for (let nav = list; nav !== dialog; nav = nav.parentElement) {
          const row = nav.parentElement;
          const adapted = row.hasAttribute('data-muse-settings-row') && nav.hasAttribute('data-muse-settings-nav');
          const left = nav.getBoundingClientRect();
          const body = Array.from(row.children).find(el => {
            if (el === nav || el.matches('button,header,footer,h1,h2,h3,[hidden]') ||
                /^(absolute|fixed)$/.test(getComputedStyle(el).position) || !el.getClientRects().length) return false;
            const right = el.getBoundingClientRect();
            return adapted || (right.left >= left.right - 1 && right.top < left.bottom && right.bottom > left.top);
          });
          if (!body) continue;
          mark(dialog,'',next);
          for (let parent = row.parentElement; row !== dialog && parent !== dialog; parent = parent.parentElement)
            mark(parent,'-wrap',next);
          mark(row,'-row',next);
          mark(nav,'-nav',next);
          mark(list,'-list',next);
          mark(body,'-body',next);
          return;
        }
      }
      let pending = false;
      function update() {
        pending = false;
        const next = new Map();
        document.querySelectorAll(dialogs).forEach(dialog => identify(dialog,next));
        // 无 dialog 语义的自绘设置，只从确定的设置标题向上寻找悬浮面板。
        if (!next.size) {
          for (const title of document.querySelectorAll('h1,h2,h3,[role="heading"]')) {
            if (!/^(设置|settings)$/i.test(title.textContent.trim()) || title.closest(dialogs)) continue;
            for (let parent = title.parentElement; parent && parent !== document.body; parent = parent.parentElement) {
              if (getComputedStyle(parent).position !== 'fixed') continue;
              identify(parent,next);
              break;
            }
            if (next.size) break;
          }
        }
        marked.forEach((keys,el) => keys.forEach(key => {
          if (!next.get(el)?.has(key)) el.removeAttribute(key);
        }));
        marked = next;
      }
      function schedule() {
        if (!pending) { pending = true; setTimeout(update,32); }
      }
      new MutationObserver(records => {
        // 没打开面板时，不因聊天流式文字刷新而反复扫描整页。
        if (marked.size || records.some(r => r.type === 'attributes' ||
          (r.type === 'characterData' && /^(设置|settings)$/i.test(r.target.data.trim())) ||
          Array.from(r.addedNodes).some(n => n.nodeType === 1 || /^(设置|settings)$/i.test(n.textContent.trim())))) schedule();
      }).observe(document.documentElement, {subtree:true,childList:true,characterData:true,
        attributes:true,attributeFilter:['open','hidden','aria-hidden','data-state','role']});
      window.addEventListener('resize',schedule);
      update();
    })();
    """#
}
