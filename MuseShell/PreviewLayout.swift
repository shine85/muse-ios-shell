import Foundation

/// Only lays out renderable preview DOM; it does not decode file formats.
enum PreviewLayout {
    static let script = #"""
    (function installPreview(window, embedded, onLayout) {
      var document = window.document;
      var previous = window.__musePreviewLayoutInstalled;
      if (previous && previous.root === document.documentElement) { return previous.refresh(embedded,onLayout); }
      if (previous) previous.dispose();
      var rootSelector = '[data-file-preview],[data-preview],[data-testid*="preview"],[data-testid*="artifact"],[class*="preview"],[class*="viewer"],[class*="artifact"],[class*="docx-container"],.docx-wrapper';
      var pageSelector = '[data-fixed-page],.docx-wrapper>section.docx,.docx-wrapper>.docx,[data-page-number][data-page-width]';
      var pending = false;
      var embeddedContext = !!embedded;
      var embeddedPreviewSelector = '[data-file-preview],[data-preview],[data-testid*="preview"],[data-testid*="artifact"],.docx-wrapper,[class*="docx-container"]';
      var timer;
      var lastSize;
      var owned = new WeakMap();
      var ratios = new WeakMap();
      var wordHosts = new Set();
      var wordScrollers = new Set();
      var observed = new Set();
      var requiredObservers;
      var mutation = new window.MutationObserver(schedule);
      var resize = typeof window.ResizeObserver === 'function' ? new window.ResizeObserver(schedule) : null;
      window.__musePreviewLayoutInstalled = {
        root:document.documentElement,
        refresh:function (context, callback) { embeddedContext = embeddedContext || !!context; onLayout = callback || onLayout; return run(); },
        dispose:function () {
          window.clearTimeout(timer);
          mutation.disconnect();
          if (resize) resize.disconnect();
          onLayout = null;
          document.removeEventListener('load',schedule,true);
          window.removeEventListener('resize',schedule);
          window.removeEventListener('orientationchange',schedule);
          if (window.visualViewport) window.visualViewport.removeEventListener('resize',schedule);
        }
      };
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
        timer = window.setTimeout(run, 0);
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
      function setOwned(element, values, priority) {
        var entries = {};
        Object.keys(values).forEach(function (key) {
          entries[key] = { value:element.style.getPropertyValue(key), priority:element.style.getPropertyPriority(key) };
          element.style.setProperty(key, values[key], priority || '');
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
      // A zoomed WebKit iframe may paint in innerWidth units while laying out
      // its root at a smaller clientWidth. Fit the paper only once, in paint units.
      function fitWordWrapper(wrapper, root) {
        if (!wrapper.querySelector(':scope > .docx') || viewerOwnsScale(wrapper,root)) return;
        var style = window.getComputedStyle(wrapper);
        var values = {};
        if (window.innerWidth > document.documentElement.clientWidth + 1 && window.frameElement &&
            Math.abs(window.frameElement.clientWidth - window.innerWidth) <= 1) {
          values['min-width'] = window.innerWidth + 'px';
          values['box-sizing'] = 'border-box';
        }
        // Reclaim decorative gutters on narrow screens, never the paper's own margins.
        if (window.innerWidth <= 600) {
          if (parseFloat(style.paddingLeft) > 8) values['padding-left'] = '8px';
          if (parseFloat(style.paddingRight) > 8) values['padding-right'] = '8px';
        }
        if (Object.keys(values).length) {
          setOwned(wrapper,values,'important');
          wordHosts.add(wrapper);
        }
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
        var gap = parseFloat(style.marginBottom) || 0;
        setOwned(page, {
          'transform':'scale(' + scale + ')',
          'transform-origin':'0 0',
          'align-self':'flex-start',
          'justify-self':'start',
          'margin-left':'0px',
          'margin-bottom':(gap - naturalHeight * (1-scale)) + 'px'
        });
        owned.get(page)['margin-bottom'].gap = gap;
        watch(parent);
      }
      // A zoomed desktop slot can clip the document even when its paper fits.
      // Keep the viewer's zoom and give longer pages a scrollable outer viewport.
      function fitWordHost(frame, root) {
        for (var el = frame.parentElement; el; el = el.parentElement) {
          if (wordHosts.has(el)) break;
          var style = window.getComputedStyle(el);
          var zoom = parseFloat(style.zoom) || 1;
          var slot = el !== root && el.childElementCount === 1 && zoom < 0.999;
          var clipped = style.overflowY === 'hidden' || style.overflowY === 'clip';
          // Readers that already scroll need position tracking without owning their styles.
          if (slot || clipped || style.overflowY === 'auto' || style.overflowY === 'scroll') wordScrollers.add(el);
          if (slot || clipped) {
            var values = slot ? {'height':'auto','max-height':'none','flex-shrink':'0'} : {};
            if (clipped) values['overflow-y'] = 'auto';
            setOwned(el,values,'important');
            wordHosts.add(el);
          }
          if (el === root) break;
        }
      }
      function fitFrame(frame, root) {
        release(frame);
        // Only a readable preview document can opt into content-sized Word layout.
        var doc = null;
        if (frame.tagName === 'IFRAME') {
          try { doc = frame.contentWindow.document; }
          catch (error) { if (error.name !== 'SecurityError') throw error; }
        }
        var word = doc && doc.querySelector('.docx-wrapper>section.docx,.docx-wrapper>.docx');
        var previewDocument = doc && doc.querySelector(embeddedPreviewSelector);
        if (word) fitWordHost(frame, root);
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
          var units = word ? wordUnits(frame,doc) : 1;
          width = Math.min(width, contentWidth(root) * units);
          if (declaredWidth > 0) width = Math.min(width, declaredWidth);
          if (width > 0) {
            frame.style.setProperty('box-sizing','border-box');
            frame.style.setProperty('max-width','100%');
            frame.style.setProperty('width',width+'px');
            if (!word) frame.style.setProperty('height',(width/ratio)+'px');
          }
        }
        watch(frame.parentElement);
        if (frame.tagName !== 'IFRAME') return;
        // document.open/write replaces DOM and listeners while retaining Window globals.
        // Reinstall against the current root instead of trusting the old installed marker.
        if (!doc || !doc.body || !previewDocument) return;
        var height = installPreview(frame.contentWindow, true, schedule);
        if (!word) return;
        var frameStyle = frame.ownerDocument.defaultView.getComputedStyle(frame);
        var border = (parseFloat(frameStyle.borderTopWidth) || 0) + (parseFloat(frameStyle.borderBottomWidth) || 0);
        var paintWidth = doc.defaultView.innerWidth;
        if (height > 0 && frame.clientWidth > 0 && paintWidth > 0) {
          // A column flex viewer must not shrink the readable document back to
          // its old slot height after the paper has been measured.
          setOwned(frame, {'flex-shrink':'0','max-height':'none','height':(Math.ceil(height * frame.clientWidth / paintWidth)+border)+'px'},'important');
        }
      }
      // WebKit can report the iframe in desktop CSS pixels and lay out its
      // child in phone pixels. Transforms alone do not change either width.
      function wordUnits(frame, doc) {
        var viewport = doc.documentElement.clientWidth;
        return viewport > 0 && frame.clientWidth > 0 ? frame.clientWidth / viewport : 1;
      }
      function wordHeight(doc) {
        var height = 0;
        Array.prototype.forEach.call(doc.querySelectorAll('.docx-wrapper'),function (wrapper) {
          var wrapperRect = wrapper.getBoundingClientRect();
          var style = doc.defaultView.getComputedStyle(wrapper);
          var bottom = 0;
          // Measure paper flow, not a wrapper min-height tied to the frame viewport.
          Array.prototype.forEach.call(wrapper.children,function (page) {
            if (!page.matches('section.docx,.docx') || !page.getClientRects().length) return;
            var rect = page.getBoundingClientRect();
            // Use the page gap before fitPage's negative height compensation.
            var entry = owned.get(page);
            var margin = entry ? entry['margin-bottom'].gap : parseFloat(doc.defaultView.getComputedStyle(page).marginBottom) || 0;
            bottom = Math.max(bottom,rect.bottom - wrapperRect.top + Math.max(0,margin));
          });
          if (!bottom) bottom = wrapperRect.height;
          height = Math.max(height, wrapperRect.top + doc.defaultView.scrollY + bottom + (parseFloat(style.paddingBottom) || 0) + (parseFloat(style.borderBottomWidth) || 0));
        });
        return height;
      }
      function semanticRoot(element) {
        if (element.matches('[data-file-preview],[data-preview],[data-testid*="preview"],[data-testid*="artifact"],[class*="docx-container"],.docx-wrapper')) return true;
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
          if (embedded) Array.prototype.forEach.call(root.querySelectorAll('.docx-wrapper'),function (wrapper) { fitWordWrapper(wrapper,root); });
          var pages = Array.prototype.slice.call(root.querySelectorAll(pageSelector));
          pages.filter(function (page) { return !pages.some(function (other) { return other !== page && other.contains(page); }); }).forEach(function (page) { fitPage(page,root); });
          Array.prototype.forEach.call(root.querySelectorAll('iframe,embed,object'),function (frame) { fitFrame(frame,root); });
        });
      }
      function run() {
        pending = false;
        var state = window.__musePreviewLayoutInstalled;
        if (state.root && state.root !== document.documentElement) { return installPreview(window,embeddedContext,onLayout); }
        window.__musePreviewLayoutInstalled.root = document.documentElement;
        mutation.disconnect();
        requiredObservers = new Set();
        // Releasing a frame's temporary height can clamp its scroller to zero
        // before the new page dimensions have been applied.
        var positions = new Map();
        wordScrollers.forEach(function (host) {
          if (host.scrollTop) positions.set(host,host.scrollTop);
        });
        wordScrollers.clear();
        wordHosts.forEach(release);
        wordHosts.clear();
        window.clearTimeout(timer);
        // Only the parent of a readable preview activates an embedded document.
        if (window.top === window || embeddedPreview()) layout(document, embeddedPreview());
        positions.forEach(function (top,host) {
          if (wordScrollers.has(host) && host.scrollTop !== top) host.scrollTop = top;
        });
        observed.forEach(function (element) {
          if (requiredObservers.has(element)) return;
          resize.unobserve(element);
          observed.delete(element);
        });
        if (document.documentElement) mutation.observe(document.documentElement,{subtree:true,childList:true,attributes:true,attributeFilter:['class','style','width','height','src','srcdoc','hidden','open']});
        var height = wordHeight(document);
        var size = window.innerWidth + ':' + height;
        if (onLayout && size !== lastSize) { lastSize = size; onLayout(); }
        return height;
      }
      document.addEventListener('load',schedule,true);
      window.addEventListener('resize',schedule);
      window.addEventListener('orientationchange',schedule);
      if (window.visualViewport) window.visualViewport.addEventListener('resize',schedule);
      return run();
    })(window, false);
    """#
}
