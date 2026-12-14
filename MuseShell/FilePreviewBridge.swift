import Foundation

/// HTTP remains a WebKit navigation/download; only frame-local blob/data bytes cross this bridge.
enum FilePreviewBridge {
    static let script = #"""
    (function () {
      if (window.__museFilePreviewInstalled) return;
      window.__museFilePreviewInstalled = true;
      var embeds = new Map();
      var active = new Map();
      var sourceIDs = new Set();
      var slots = new Map();
      var childLayouts = new Map();
      var pendingDownloads = [];
      var sequence = 0;
      var pending = false;
      var blockBytes = 384 * 1024;
      function post(message) { return window.webkit.messageHandlers.shellFilePreview.postMessage(message); }
      function isPDF(type, url) {
        return String(type || '').split(';')[0].toLowerCase() === 'application/pdf' || /\.pdf(?:[?#]|$)/i.test(url || '') || /^data:application\/pdf[;,]/i.test(url || '');
      }
      function local(url) { return /^(blob:|data:)/i.test(url); }
      function geometry(message) {
        if (window.parent === window) {
          var v=window.visualViewport;message.viewportWidth=v ? v.width : innerWidth;
          if(v){message.rect.x-=v.offsetLeft;message.rect.y-=v.offsetTop;message.clip.x-=v.offsetLeft;message.clip.y-=v.offsetTop;}
          post(message); return;
        }
        window.parent.postMessage({shellDocumentLayout:true, message:message, width:innerWidth, height:innerHeight},'*');
      }
      function intersect(a,b) {
        var x=Math.max(a.x,b.x), y=Math.max(a.y,b.y);
        return {x:x,y:y,width:Math.max(0,Math.min(a.x+a.width,b.x+b.width)-x),height:Math.max(0,Math.min(a.y+a.height,b.y+b.height)-y)};
      }
      function bounds(element) { var r=element.getBoundingClientRect(); return {x:r.left,y:r.top,width:r.width,height:r.height}; }
      function sourceURL(element){return element.tagName==='A' ? element.href : element.tagName==='FORM' ? element.action : ''; }
      function canMount(source){
        if(!source || !source.isConnected || !source.getClientRects().length)return false;
        var rect=bounds(source);if(rect.width<=0 || rect.height<=0)return false;
        if(/hidden|collapse/.test(getComputedStyle(source).visibility) ||
           (source.parentElement && /hidden|collapse/.test(getComputedStyle(source.parentElement).visibility)))return false;
        for(var element=source;element;element=element.parentElement){
          if(Number(getComputedStyle(element).opacity)===0)return false;
        }
        return true;
      }
      function relay(data,source){
        var frames=document.querySelectorAll('iframe');
        for(var i=0;i<frames.length;i++){
          var f=frames[i]; if(f.contentWindow!==source) continue;
          var r=bounds(f),tx=r.width/Math.max(1,f.offsetWidth),ty=r.height/Math.max(1,f.offsetHeight);
          var sx=f.clientWidth*tx/Math.max(1,data.width),sy=f.clientHeight*ty/Math.max(1,data.height);
          function convert(a){return{x:r.x+f.clientLeft*tx+a.x*sx,y:r.y+f.clientTop*ty+a.y*sy,width:a.width*sx,height:a.height*sy};}
          var message={kind:'layout',id:data.message.id,removed:data.message.removed===true,rect:convert(data.message.rect),clip:convert(data.message.clip)};
          message.clip=intersect(message.clip,intersect(r,{x:0,y:0,width:innerWidth,height:innerHeight}));
          for(var p=f.parentElement;p;p=p.parentElement){var s=getComputedStyle(p);if(/auto|scroll|hidden|clip/.test(s.overflow+s.overflowX+s.overflowY))message.clip=intersect(message.clip,bounds(p));}
          geometry(message); return true;
        }
        return false;
      }
      window.addEventListener('message',function(event){
        var data=event.data; if(!data || data.shellDocumentLayout!==true || !data.message || data.message.kind!=='layout') return;
        childLayouts.set(data.message.id,{data:data,source:event.source});relay(data,event.source);
      });
      function layout() {
        childLayouts.forEach(function(entry,id){
          if(relay(entry.data,entry.source))return;
          childLayouts.delete(id);geometry({kind:'layout',id:id,removed:true,rect:{x:0,y:0,width:0,height:0},clip:{x:0,y:0,width:0,height:0}});
        });
        slots.forEach(function(entry,id){
          if(!canMount(entry.source) || sourceURL(entry.source)!==entry.url || !entry.card.isConnected){ close(id,true); return; }
          var rect=bounds(entry.surface),clip=intersect(rect,{x:0,y:0,width:innerWidth,height:innerHeight});
          for(var p=entry.surface.parentElement;p;p=p.parentElement){
            var style=getComputedStyle(p);if(/auto|scroll|hidden|clip/.test(style.overflow+style.overflowX+style.overflowY))clip=intersect(clip,bounds(p));
          }
          geometry({kind:'layout',id:id,rect:rect,clip:clip});
        });
      }
      function close(id,notify){
        var entry=slots.get(id);if(entry){slots.delete(id);entry.card.remove();}
        window.__museCancelFilePreview(id);if(notify)post({kind:'cancel',id:id});
      }
      function mountSlot(id,source,name){
        var card=document.createElement('section');card.setAttribute('data-shell-document-slot',id);card.setAttribute('data-file-preview','');
        card.style.cssText='display:block;min-width:0;max-width:100%;margin:8px 0;border:1px solid #8886;border-radius:8px;overflow:hidden;background:Canvas;color:CanvasText';
        var header=document.createElement('div');header.style.cssText='display:flex;flex-wrap:wrap;align-items:center;gap:8px;padding:8px;font:inherit';
        var title=document.createElement('span');title.textContent=name;title.style.cssText='flex:1;overflow-wrap:anywhere';header.appendChild(title);
        function button(label,fn){var b=document.createElement('button');b.type='button';b.textContent=label;b.style.cssText='font:inherit;padding:6px';b.onclick=fn;header.appendChild(b);}
        button('分享或另存',function(){post({kind:'share',id:id});});button('关闭预览',function(){close(id,true);});
        var status=document.createElement('div');status.setAttribute('role','status');status.style.cssText='padding:8px';status.textContent='正在获取附件…';
        var surface=document.createElement('div');surface.style.cssText='height:420px;min-height:240px;position:relative';
        card.appendChild(header);card.appendChild(status);card.appendChild(surface);source.insertAdjacentElement('afterend',card);
        slots.set(id,{source:source,url:sourceURL(source),card:card,status:status,surface:surface});layout();
      }
      window.__museDocumentState=function(id,message){var entry=slots.get(id);if(entry)entry.status.textContent=message;};
      window.__museRemoveDocument=function(id){close(id,false);};
      window.__museHideDocument=function(id){var entry=slots.get(id);if(entry){entry.surface.style.display='none';entry.status.textContent='已在 PDF 阅读器打开';}};
      window.__museClaimFileDownload=function(id,url,method){
        method=String(method || 'GET').toUpperCase();
        var now=Date.now();
        pendingDownloads=pendingDownloads.filter(function(item){return now-item.time<=30000 && canMount(item.source) && sourceURL(item.source)===item.url;});
        var matches=pendingDownloads.filter(function(item){return item.url===url && item.method===method;});
        if(matches.length!==1)return false;
        var pending=matches[0];
        pendingDownloads.splice(pendingDownloads.indexOf(pending),1);
        sourceIDs.add(id);mountSlot(id,pending.source,pending.name);return true;
      };
      // 只延后正在读取的附件的撤销。WebKit 即使已构造 Request 也可能还没取得字节。
      var revoke = URL.revokeObjectURL.bind(URL);
      URL.revokeObjectURL = function (url) {
        var entry = active.get(url);
        if (entry) { entry.revoke = true; return; }
        revoke(url);
      };
      function release(url, entry) {
        active.delete(url);
        if (entry.revoke) revoke(url);
      }
      function read(url, name, type, source) {
        if (active.has(url)) return active.get(url).id;
        var id = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2) + '-' + (++sequence);
        var controller = new AbortController();
        active.set(url, { id:id, controller:controller, reader:null });
        sourceIDs.add(id);
        var pdf=isPDF(type,url) || isPDF(type,name);
        // WebKit 可能等到临时 URL 被撤销后才解析字符串。在点击期间构造请求并启动读取。
        var transfer;
        try { transfer = fetch(new Request(url, {signal:controller.signal})); }
        catch (error) { transfer = Promise.reject(error); }
        function begin() {
          if (active.get(url)?.id !== id) return;
          var inline=!pdf && canMount(source) && sourceURL(source)===url;
          if(inline)mountSlot(id,source,name);
          post({kind:'begin', id:id, name:name, mimeType:type || '', pdf:pdf,inline:inline});
        }
        // 脚本触发点击后可能同步移除链接，等当前调用栈结束再选择阅读位置。
        if (source && !pdf) queueMicrotask(begin);
        else begin();
        function encode(part) {
          return new Promise(function (resolve, reject) {
            var reader = new FileReader();
            active.get(url).reader = reader;
            reader.onload = function () { resolve(reader.result.split(',')[1]); };
            reader.onerror = reader.onabort = reject;
            reader.readAsDataURL(part);
          });
        }
        async function send(part, offset, total, mime) {
          if (active.get(url)?.id !== id) throw new Error('cancelled');
          var data = await encode(part);
          if (active.get(url)?.id !== id) throw new Error('cancelled');
          // 收到原生落盘确认后再读下一块，避免 WebKit 消息队列积压整份附件。
          var accepted = await post({kind:'data', id:id, mimeType:mime, data:data, offset:offset, total:total});
          if (accepted !== true) throw new Error('write rejected');
        }
        transfer.then(async function (response) {
          if (!response.ok) throw new Error('resource unavailable');
          var total = Number(response.headers.get('Content-Length'));
          var mime = response.headers.get('Content-Type') || type || '';
          if (response.body && Number.isSafeInteger(total) && total > 0) {
            var stream = response.body.getReader();
            var buffer = new Uint8Array(Math.min(blockBytes,total)), used = 0, offset = 0;
            while (true) {
              var next = await stream.read();
              if (next.done) break;
              var bytes = next.value;
              if (bytes.length > total - offset - used) throw new Error('unexpected length');
              for (var i = 0; i < bytes.length;) {
                var count = Math.min(bytes.length-i, buffer.length-used);
                buffer.set(bytes.subarray(i,i+count),used); used += count; i += count;
                if (used === buffer.length && offset + used < total) {
                  await send(new Blob([buffer]),offset,total,mime);
                  offset += used; used = 0;
                }
              }
            }
            if (offset + used !== total) throw new Error('incomplete attachment');
            await send(new Blob([buffer.subarray(0,used)]),offset,total,mime);
          } else {
            // 部分本地响应没有长度，按 Blob 自身长度切片，禁止整文件编码。
            var blob = await response.blob();
            for (var start = 0; start < blob.size || start === 0; start += blockBytes) {
              await send(blob.slice(start,start+blockBytes),start,blob.size,blob.type || mime);
            }
          }
        }).catch(function () {
          controller.abort();
          if (active.get(url)?.id === id) post({kind:'error', id:id});
        }).finally(function () {
          if (active.get(url)?.id === id) release(url, active.get(url));
        });
        return id;
      }
      window.__museCancelFilePreview = function (id) {
        sourceIDs.delete(id);
        active.forEach(function (entry, url) {
          if (entry.id !== id) return;
          release(url, entry);
          entry.controller.abort();
          if (entry.reader && entry.reader.readyState === 1) entry.reader.abort();
        });
      };
      document.addEventListener('click', function (event) {
        var anchor = event.target && event.target.closest ? event.target.closest('a[href]') : null;
        if (!anchor) return;
        if(/^https?:/i.test(anchor.href)){pendingDownloads.push({source:anchor,url:anchor.href,method:'GET',name:anchor.getAttribute('download') || anchor.textContent.trim() || '附件',time:Date.now()});return;}
        if(!local(anchor.href))return;
        var name = anchor.getAttribute('download') || anchor.textContent.trim() || '附件';
        var type = anchor.getAttribute('type') || '';
        if (!anchor.hasAttribute('download') && !isPDF(type,anchor.href)) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        read(anchor.href,name,type,anchor);
      }, true);
      document.addEventListener('submit',function(event){var form=event.target;if(form && form.tagName==='FORM'){var method=(form.method || 'GET').toUpperCase();var url=new URL(form.action || location.href,location.href).href;pendingDownloads.push({source:form,url:url,method:method,name:'附件',time:Date.now()});}},true);
      function scan() {
        pending = false;
        embeds.forEach(function (entry, element) {
          var url = element.tagName === 'OBJECT' ? element.data : element.src;
          if (element.isConnected && url === entry.url && isPDF(element.getAttribute('type'),url) && element.getClientRects().length) return;
          if (entry.button) entry.button.remove();
          if (entry.id) { window.__museCancelFilePreview(entry.id); post({kind:'cancel',id:entry.id}); }
          embeds.delete(element);
        });
        Array.prototype.forEach.call(document.querySelectorAll('iframe[src],embed[src],object[data]'), function (element) {
          var url = element.tagName === 'OBJECT' ? element.data : element.src;
          if (!url || !isPDF(element.getAttribute('type'),url) || !element.getClientRects().length) return;
          if (embeds.has(element)) return;
          var name = element.getAttribute('title') || 'PDF 附件';
          if (local(url)) { embeds.set(element,{url:url,id:read(url,name,'application/pdf')}); return; }
          if (!/^https?:/i.test(url)) return;
          var button = document.createElement('button');
          button.type = 'button';
          button.textContent = '在 App 内阅读 PDF';
          button.style.cssText = 'display:block;margin:8px 0;padding:10px 14px;font:inherit;max-width:100%;';
          button.addEventListener('click', function () { post({kind:'remote',name:name,url:url}); });
          element.parentNode.insertBefore(button,element);
          embeds.set(element,{url:url,button:button});
        });
      }
      function schedule() { if (!pending) { pending=true; setTimeout(function(){scan();layout();},0); } }
      new MutationObserver(schedule).observe(document.documentElement,{subtree:true,childList:true,attributes:true,attributeFilter:['src','href','action','data','type','hidden','style','class']});
      window.addEventListener('pagehide',function () {
        pendingDownloads=[];
        Array.from(sourceIDs).forEach(function (id) {
          post({kind:'cancel',id:id});
          close(id,false);
        });
      });
      window.addEventListener('scroll',layout,true);
      window.addEventListener('resize',schedule);
      if(window.visualViewport){visualViewport.addEventListener('resize',layout);visualViewport.addEventListener('scroll',layout);}
      document.addEventListener('load',schedule,true);
      scan();
    })();
    """#
}
