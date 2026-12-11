import Foundation

/// Only lays out renderable preview DOM; it does not decode file formats.
enum PreviewLayout {
    static let script = #"""
    (function () {
      if (window.__musePreviewLayoutInstalled) return;
      window.__musePreviewLayoutInstalled = { refresh:schedule };
      var rootSelector = '[data-file-preview],[data-preview],[data-testid*="preview"],[data-testid*="artifact"],[class*="preview"],[class*="viewer"],[class*="artifact"],.docx-wrapper';
      var pageSelector = '[data-fixed-page],.docx-wrapper>section.docx,.docx-wrapper>.docx,[data-page-number][data-page-width]';
      var pending = false;
      var embeddedContext = false;
      var owned = new WeakMap();
      var ratios = new WeakMap();
      var observed = new Set();
      var requiredObservers;
      var mutation = new MutationObserver(schedule);
      var resize = typeof ResizeObserver === 'function' ? new ResizeObserver(schedule) : null;
      var css = '.muse-shell-preview,.muse-shell-document{box-sizing:border-box!important;min-width:0!important;max-width:100%!important;overflow-x:auto;overflow-wrap:anywhere;}' +
        '.muse-shell-preview pre,.muse-shell-document pre{box-sizing:border-box;max-width:100%;white-space:pre-wrap!important;overflow-wrap:anywhere;word-break:break-word;overflow-x:auto;}' +
        '.muse-shell-preview code,.muse-shell-document code{overflow-wrap:anywhere;word-break:break-word;}' +
        '.muse-shell-preview table,.muse-shell-document table{display:block;box-sizing:border-box;max-width:100%;overflow-x:auto;}' +
        '.muse-shell-preview img,.muse-shell-preview video,.muse-shell-preview canvas,.muse-shell-preview svg,.muse-shell-document img,.muse-shell-document video,.muse-shell-document canvas,.muse-shell-document svg{max-width:100%!important;height:auto!important;}' +
        '.muse-shell-preview audio,.muse-shell-document audio{max-width:100%;}' +
        '.muse-shell-preview.docx-wrapper,.muse-shell-preview .docx-wrapper,.muse-shell-document .docx-wrapper{max-width:100%!important;overflow-x:hidden;}';

      function schedule() {
        if (pending) return;
        pending = true;
        setTimeout(run, 0);
      }
      function watch(element) {
        if (!resize || !element) return;
        requiredObservers.add(element);
        if (observed.has(element)) return;
        observed.add(element);
        resize.observe(element);
      }
      function install(doc) {
        if (doc.getElementById('muse-shell-preview-layout')) return;
        var style = doc.createElement('style');
        style.id = 'muse-shell-preview-layout';
        style.textContent = css;
        (doc.head || doc.documentElement).appendChild(style);
      }
      function contentWidth(element) {
        if (!element) return 0;
        var style = element.ownerDocument.defaultView.getComputedStyle(element);
        return Math.max(0, element.clientWidth - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0));
      }
      function release(element) {
        var entries = owned.get(element);
        if (!entries) return;
        Object.keys(entries).forEach(function (key) {
          var entry = entries[key];
          if (element.style.getPropertyValue(key) !== entry.applied || element.style.getPropertyPriority(key) !== entry.appliedPriority) return;
          if (entry.value) element.style.setProperty(key, entry.value, entry.priority);
          else element.style.removeProperty(key);
        });
        owned.delete(element);
      }
      function setOwned(element, values) {
        var entries = {};
        Object.keys(values).forEach(function (key) {
          entries[key] = { value:element.style.getPropertyValue(key), priority:element.style.getPropertyPriority(key) };
          element.style.setProperty(key, values[key]);
          entries[key].applied = element.style.getPropertyValue(key);
          entries[key].appliedPriority = element.style.getPropertyPriority(key);
        });
        owned.set(element, entries);
      }
      function viewerOwnsScale(element, root) {
        for (var current = element; current; current = current.parentElement) {
          var style = current.ownerDocument.defaultView.getComputedStyle(current);
          var zoom = parseFloat(style.zoom);
          if ((style.transform && style.transform !== 'none') || (zoom && Math.abs(zoom - 1) > 0.001)) return true;
          if (current === root) break;
        }
        return false;
      }
      function fitPage(page, root) {
        release(page);
        if (viewerOwnsScale(page, root)) return;
        var parent = page.parentElement;
        var width = contentWidth(parent);
        var naturalWidth = page.offsetWidth;
        var naturalHeight = page.offsetHeight;
        if (!(width > 0 && naturalWidth > width + 1 && naturalHeight > 0)) return;
        var scale = width / naturalWidth;
        var style = page.ownerDocument.defaultView.getComputedStyle(page);
        setOwned(page, {
          'transform':'scale(' + scale + ')',
          'transform-origin':'0 0',
          'align-self':'flex-start',
          'justify-self':'start',
          'margin-left':'0px',
          'margin-bottom':((parseFloat(style.marginBottom) || 0) - naturalHeight * (1-scale)) + 'px'
        });
        watch(parent);
      }
      function fitFrame(frame) {
        var declaredWidth = parseFloat(frame.getAttribute('width'));
        var declaredHeight = parseFloat(frame.getAttribute('height'));
        var ratio = declaredWidth > 0 && declaredHeight > 0 ? declaredWidth / declaredHeight : ratios.get(frame);
        if (!ratio) {
          var rect = frame.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0) {
            ratio = rect.width / rect.height;
            ratios.set(frame, ratio);
          }
        }
        if (ratio) {
          var width = contentWidth(frame.parentElement);
          if (declaredWidth > 0) width = Math.min(width, declaredWidth);
          if (width > 0) {
            frame.style.setProperty('box-sizing','border-box');
            frame.style.setProperty('max-width','100%');
            frame.style.setProperty('width',width+'px');
            frame.style.setProperty('height',(width/ratio)+'px');
          }
        }
        watch(frame.parentElement);
        if (frame.tagName !== 'IFRAME') return;
        // contentDocument is null for opaque/cross-origin frames; their renderer owns its interior.
        // Notify injected same-origin documents without reading an opaque frame's DOM.
        if (frame.contentWindow) frame.contentWindow.postMessage('muse-shell-preview-context','*');
      }
      function semanticRoot(element) {
        if (element.matches('[data-file-preview],[data-preview],[data-testid*="preview"],[data-testid*="artifact"],.docx-wrapper')) return true;
        var names = (element.getAttribute('class') || '').split(/\s+/);
        return names.some(function (name) { return name.indexOf('muse-shell-') !== 0 && /preview|viewer|artifact/i.test(name); });
      }
      function embeddedPreview() {
        return window.top !== window && embeddedContext;
      }
      function layout(doc, embedded) {
        if (!doc.documentElement || !doc.body) return;
        var candidates = embedded ? [doc.body] : Array.prototype.slice.call(doc.querySelectorAll(rootSelector)).filter(semanticRoot);
        var roots = candidates.filter(function (element) {
          if (element === doc.documentElement || (!embedded && element === doc.body)) return false;
          return !candidates.some(function (other) { return other !== element && other.contains(element); });
        });
        if (roots.length) install(doc);
        roots.forEach(function (root) {
          if (!root.getClientRects().length) return;
          root.classList.add(embedded ? 'muse-shell-document' : 'muse-shell-preview');
          watch(root); watch(root.parentElement);
          var pages = Array.prototype.slice.call(root.querySelectorAll(pageSelector));
          pages.filter(function (page) { return !pages.some(function (other) { return other !== page && other.contains(page); }); }).forEach(function (page) { fitPage(page,root); });
          Array.prototype.forEach.call(root.querySelectorAll('iframe,embed,object'),fitFrame);
        });
      }
      function run() {
        pending = false;
        mutation.disconnect();
        requiredObservers = new Set();
        // Every injected frame owns its document. Authentication and opaque frames keep their layout.
        if (window.top === window || embeddedPreview()) layout(document, embeddedPreview());
        observed.forEach(function (element) {
          if (requiredObservers.has(element)) return;
          resize.unobserve(element);
          observed.delete(element);
        });
        if (document.documentElement) mutation.observe(document.documentElement,{subtree:true,childList:true,attributes:true,attributeFilter:['class','style','width','height','src','srcdoc','hidden','open']});
      }
      document.addEventListener('load',schedule,true);
      window.addEventListener('message',function (event) {
        if (event.data !== 'muse-shell-preview-context' || event.source !== window.parent) return;
        if (!window.origin || window.origin === 'null' || event.origin !== window.origin) return;
        embeddedContext = true;
        schedule();
      });
      window.addEventListener('resize',schedule);
      window.addEventListener('orientationchange',schedule);
      if (window.visualViewport) window.visualViewport.addEventListener('resize',schedule);
      run();
    })();
    """#
}
