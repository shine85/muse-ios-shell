import Foundation
import CoreFoundation

/// Attachment-only metadata. Never accepts document text, filenames, URLs, headers or bodies.
@MainActor
final class FilePreviewDiagnostics {
    private(set) var events: [[String: Any]] = []
    private static let labels: [String: Set<String>] = [
        "source": ["fetch", "xhr", "click", "bridge", "wk-download", "media"],
        "result": ["download", "response", "network-error", "started", "finished", "failed", "cancelled", "state", "waiting", "playing"],
        "method": ["GET", "POST", "other"],
        "mime": ["word", "pdf", "sheet", "presentation", "text", "json", "html", "binary", "other", "missing"],
        "error": ["TypeError", "AbortError", "NetworkError", "SecurityError", "SyntaxError", "other"],
        "media": ["video", "audio"],
        "state": ["loadstart", "loadedmetadata", "loadeddata", "canplay", "play", "playing", "waiting", "stalled", "suspend", "abort", "error", "emptied", "pause", "ended", "download-failure", "download-action", "local-link", "http-link", "read", "decode", "save"]
    ]

    func record(_ event: [String: Any]) {
        guard event.count <= 12, JSONSerialization.isValidJSONObject(event),
              let data = try? JSONSerialization.data(withJSONObject: event), data.count <= 1024,
              let source = event["source"] as? String, Self.labels["source"]!.contains(source),
              let result = event["result"] as? String, Self.labels["result"]!.contains(result) else { return }
        var safe: [String: Any] = [:]
        for (key, values) in Self.labels {
            if let value = event[key] as? String, values.contains(value) { safe[key] = value }
        }
        for (key, range) in ["status": 0...599, "code": -100_000...100_000, "elapsedMs": 0...120_000, "readyState": 0...4, "networkState": 0...3] {
            if let value = Self.integer(event[key], range: range) { safe[key] = value }
        }
        safe["timeMs"] = Int64(Date().timeIntervalSince1970 * 1000)
        events.append(safe)
        if events.count > 64 { events.removeFirst(events.count - 64) }
    }

    func export(snapshot: String?) -> [String: Any] {
        var report: [String: Any] = ["version": 1, "events": events]
        guard let bytes = snapshot?.data(using: .utf8), bytes.count <= 65_536,
              let input = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return report }
        if let value = Self.boolean(input["downloadFailureVisible"]) { report["downloadFailureVisible"] = value }
        if let frames = input["frames"] as? [[String: Any]] {
            report["frames"] = frames.prefix(8).map { frame -> [String: Any] in
                var safe = Self.metrics(frame, keys: ["width", "height", "scrollWidth", "scrollHeight", "bodyZoom", "paragraphCount"])
                if let access = frame["access"] as? String, ["readable", "opaque"].contains(access) { safe["access"] = access }
                if let nodes = frame["nodes"] as? [[String: Any]] {
                    safe["nodes"] = nodes.prefix(24).compactMap { node -> [String: Any]? in
                        guard let role = node["role"] as? String, ["preview", "docx-wrapper", "fixed-page", "heading", "paragraph", "iframe", "canvas", "media"].contains(role) else { return nil }
                        var entry = Self.metrics(node, keys: ["x", "y", "width", "height", "scrollWidth", "scrollHeight", "fontSize", "lineHeight", "zoom", "readyState", "networkState", "mediaErrorCode"])
                        entry["role"] = role
                        for key in ["visible", "transformed", "srcPresent", "currentSrcPresent", "paused", "muted", "controls", "autoplay"] { if let value = Self.boolean(node[key]) { entry[key] = value } }
                        for key in ["overflowX", "overflowY"] {
                            if let value = node[key] as? String, ["visible", "hidden", "clip", "scroll", "auto"].contains(value) { entry[key] = value }
                        }
                        return entry
                    }
                }
                return safe
            }
        }
        return report
    }

    private static func integer(_ value: Any?, range: ClosedRange<Int>) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, range.contains(number.intValue), number.doubleValue == Double(number.intValue) else { return nil }
        return number.intValue
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func metrics(_ input: [String: Any], keys: [String]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in keys {
            guard let number = input[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, abs(number.doubleValue) <= 1_000_000 else { continue }
            result[key] = number.doubleValue
        }
        return result
    }

    static func mime(_ value: String?) -> String {
        let type = value?.split(separator: ";").first?.lowercased() ?? ""
        switch type {
        case "application/msword", "application/vnd.openxmlformats-officedocument.wordprocessingml.document": return "word"
        case "application/pdf": return "pdf"
        case "application/vnd.ms-excel", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": return "sheet"
        case "application/vnd.ms-powerpoint", "application/vnd.openxmlformats-officedocument.presentationml.presentation": return "presentation"
        case "text/plain", "text/csv": return "text"
        case "application/json": return "json"
        case "text/html": return "html"
        case "application/octet-stream": return "binary"
        case "": return "missing"
        default: return "other"
        }
    }

    static let script = #"""
    (function(){
      if(window.__museFileDiagnosticInstalled)return;
      window.__museFileDiagnosticInstalled=true;
      var lastDownload=-Infinity;
      function send(event){try{window.webkit.messageHandlers.shellFileDiagnostic.postMessage(event);}catch(_){}}
      var failureText='下载文件失败';
      var toastObserver=new MutationObserver(function(records){if(performance.now()-lastDownload>15000)return;for(var i=0;i<records.length;i++){var record=records[i],nodes=record.addedNodes;if(record.type==='characterData')nodes=[record.target.parentElement];for(var j=0;j<nodes.length;j++){var node=nodes[j];if(!node || node.nodeType!==1)continue;var text=node.textContent || '';if(text===failureText || (node.querySelector && Array.prototype.some.call(node.querySelectorAll('*'),function(child){return child.textContent===failureText;}))){send({source:'click',result:'failed',state:'download-failure'});return;}}}});
      var mediaStates={loadstart:'state',loadedmetadata:'state',loadeddata:'state',canplay:'state',play:'state',playing:'playing',waiting:'waiting',stalled:'waiting',suspend:'state',abort:'state',error:'failed',emptied:'state',pause:'state',ended:'state'};
      var eventListenersInstalled=false,observerConnected=false;
      function installListeners(){
        if(!eventListenersInstalled){
          eventListenersInstalled=true;
          window.removeEventListener('click',onClick,true);
          window.addEventListener('click',onClick,true);
          Object.keys(mediaStates).forEach(function(type){window.removeEventListener(type,onMedia,true);window.addEventListener(type,onMedia,true);});
        }
        if(!observerConnected && document.documentElement){
          observerConnected=true;
          toastObserver.observe(document,{subtree:true,childList:true,characterData:true});
        }
        if(!observerConnected)setTimeout(installListeners,0);
      }
      function rearm(){eventListenersInstalled=false;observerConnected=false;setTimeout(installListeners,0);}
      function mime(value){
        var type=String(value || '').split(';')[0].toLowerCase();
        var types={'application/msword':'word','application/vnd.openxmlformats-officedocument.wordprocessingml.document':'word','application/pdf':'pdf','application/vnd.ms-excel':'sheet','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet':'sheet','application/vnd.ms-powerpoint':'presentation','application/vnd.openxmlformats-officedocument.presentationml.presentation':'presentation','text/plain':'text','text/csv':'text','application/json':'json','text/html':'html','application/octet-stream':'binary'};
        return type ? types[type] || 'other' : 'missing';
      }
      function method(value){value=String(value || 'GET').toUpperCase();return /^(GET|POST)$/.test(value) ? value : 'other';}
      function elapsed(start){return Math.min(120000,Math.max(0,Math.round(performance.now()-start)));}
      function response(source,status,type,verb,start){
        var label=mime(type);
        if(status>=400 || status===0 || ['word','pdf','sheet','presentation','binary'].indexOf(label)>=0 || performance.now()-lastDownload<15000)
          send({source:source,result:'response',status:status,mime:label,method:verb,elapsedMs:elapsed(start)});
      }
      function onClick(event){
        var target=event.target && event.target.closest ? event.target.closest('a,button,[role=button],[role=menuitem]') : null;
        if(!target)return;
        if(!target.hasAttribute('download') && !/下载|download/i.test((target.getAttribute('aria-label') || '')+' '+target.textContent.slice(0,100)))return;
        var state='download-action';
        if (target.tagName==='A' && target.hasAttribute('download')) {
          if (/^(blob|data):$/i.test(target.protocol)) state='local-link';
          else if (/^https?:$/i.test(target.protocol)) state='http-link';
        }
        lastDownload=performance.now();send({source:'click',result:'download',state:state});
      }
      var originalFetch=window.fetch;
      window.fetch=function(){
        var start=performance.now(),input=arguments[0],options=arguments[1];
        var promise=originalFetch.apply(this,arguments);
        try{
          var verb=method(options && options.method || input && input.method);
          return promise.then(function(r){
            try{response('fetch',r.status,r.headers.get('Content-Type'),verb,start);}catch(_){}
            return r;
          },function(e){
            try{send({source:'fetch',result:'network-error',method:verb,elapsedMs:elapsed(start),error:e && ['TypeError','AbortError','NetworkError','SecurityError','SyntaxError'].indexOf(e.name)>=0 ? e.name : 'other'});}catch(_){}
            throw e;
          });
        }catch(_){}
        return promise;
      };
      var xhrOpen=XMLHttpRequest.prototype.open,xhrSend=XMLHttpRequest.prototype.send,methods=new WeakMap();
      XMLHttpRequest.prototype.open=function(){var result=xhrOpen.apply(this,arguments);methods.set(this,method(arguments[0]));return result;};
      XMLHttpRequest.prototype.send=function(){
        var xhr=this,start=performance.now(),verb=methods.get(xhr) || 'other';
        function done(){
          xhr.removeEventListener('loadend',done);
          try{if(xhr.status===0)send({source:'xhr',result:'network-error',method:verb,elapsedMs:elapsed(start)});
          else response('xhr',xhr.status,xhr.getResponseHeader('Content-Type'),verb,start);}catch(_){}
        }
        xhr.addEventListener('loadend',done);
        try{return xhrSend.apply(this,arguments);}catch(error){xhr.removeEventListener('loadend',done);throw error;}
      };
      function onMedia(event){
        var element=event.target;if(!element || (element.tagName!=='VIDEO' && element.tagName!=='AUDIO'))return;
        var error=element.error;
        var type=event.type;
        send({source:'media',result:type==='error'?'failed':mediaStates[type],media:element.tagName.toLowerCase(),state:type,readyState:element.readyState,networkState:element.networkState,code:error && error.code});
      }
      // document.open/write can clear listeners and observers; re-arm after the new root exists.
      var originalOpen=Document.prototype.open,originalClose=Document.prototype.close;
      Document.prototype.open=function(){var result=originalOpen.apply(this,arguments);rearm();return result;};
      Document.prototype.close=function(){var result=originalClose.apply(this,arguments);rearm();return result;};
      window.addEventListener('DOMContentLoaded',rearm,true);
      setTimeout(installListeners,0);
    })();
    """#

    // Evaluated only when the user exports diagnostics. Same-origin DOM only, bounded output.
    static let summaryScript = #"""
    JSON.stringify((function(){
      var frames=[],failure=false;
      function round(value){return isFinite(value) ? Math.round(value*100)/100 : 0;}
      function scan(win,depth){
        if(frames.length>=8 || depth>3)return;
        var doc;try{doc=win.document;if(!doc || !doc.documentElement)throw new Error();}catch(_){frames.push({access:'opaque'});return;}
        var body=doc.body,entry={access:'readable',width:round(win.innerWidth),height:round(win.innerHeight),scrollWidth:doc.documentElement.scrollWidth,scrollHeight:doc.documentElement.scrollHeight,bodyZoom:body ? parseFloat(win.getComputedStyle(body).zoom) || 1 : 1,nodes:[],paragraphCount:0};
        frames.push(entry);
        var roots=Array.prototype.slice.call(doc.querySelectorAll('[data-file-preview],[data-preview],[class*=preview],[class*=viewer],[class*=artifact],.docx-wrapper,[class*=docx-container]'));
        if(depth>0 && body)roots=[body];
        roots=roots.filter(function(root){return !roots.some(function(other){return other!==root && other.contains(root);});});
        var seen=new Set();
        function node(el,role){
          if(seen.has(el) || entry.nodes.length>=24)return;seen.add(el);
          var r=el.getBoundingClientRect(),s=win.getComputedStyle(el);
          entry.nodes.push({role:role,x:round(r.x),y:round(r.y),width:round(r.width),height:round(r.height),scrollWidth:el.scrollWidth,scrollHeight:el.scrollHeight,fontSize:round(parseFloat(s.fontSize)),lineHeight:round(parseFloat(s.lineHeight)),zoom:parseFloat(s.zoom) || 1,transformed:s.transform!=='none',visible:!!el.getClientRects().length && s.visibility!=='hidden' && s.display!=='none',overflowX:s.overflowX,overflowY:s.overflowY});
        }
        for(var i=0;i<roots.length && i<16;i++){
          var root=roots[i];if(!root.getClientRects().length)continue;node(root,root.classList.contains('docx-wrapper')?'docx-wrapper':'preview');
          entry.paragraphCount+=root.querySelectorAll('p').length;
          var elements=root.querySelectorAll('.docx-wrapper,section.docx,[data-fixed-page],[data-page-number][data-page-width],h1,h2,h3,p,iframe,canvas,video,audio');
          for(var j=0;j<elements.length && entry.nodes.length<24;j++){var el=elements[j],role=el.classList.contains('docx-wrapper')?'docx-wrapper':el.matches('section.docx,[data-fixed-page],[data-page-number][data-page-width]')?'fixed-page':/^H[123]$/.test(el.tagName)?'heading':el.tagName==='P'?'paragraph':el.matches('video,audio')?'media':el.tagName.toLowerCase();node(el,role);if(role==='media'){var mediaError=el.error,mediaNode=entry.nodes[entry.nodes.length-1];mediaNode.srcPresent=!!el.getAttribute('src');mediaNode.currentSrcPresent=!!el.currentSrc;mediaNode.readyState=el.readyState;mediaNode.networkState=el.networkState;mediaNode.mediaErrorCode=mediaError ? mediaError.code : 0;mediaNode.paused=el.paused;mediaNode.muted=el.muted;mediaNode.controls=el.controls;mediaNode.autoplay=el.autoplay;}}
        }
        if(body){var walker=doc.createTreeWalker(body,4),text,count=0;while((text=walker.nextNode()) && count++<3000){if(text.nodeValue.trim()==='下载文件失败' && text.parentElement && text.parentElement.getClientRects().length){failure=true;break;}}}
        var children=doc.querySelectorAll('iframe');for(var k=0;k<children.length && frames.length<8;k++)scan(children[k].contentWindow,depth+1);
      }
      scan(window,0);return {frames:frames,downloadFailureVisible:failure};
    })())
    """#
}
