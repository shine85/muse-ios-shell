// Exact proposed VM-wake route: real loopback metadata rejection, byte fidelity,
// existing token401 preservation and original transport for neighboring routes.
const fs=require('node:fs'),http=require('node:http'),vm=require('node:vm'),path=require('node:path'),assert=require('node:assert/strict');
const sourcePath=process.argv[2]||path.join(__dirname,'../MuseShell/LegacyWebKitAuthBridge.swift');
const timeout=setTimeout(()=>{console.error('FAIL: wake contract exceeded 60 seconds');process.exit(1);},60000);
async function main(){
  const source=fs.readFileSync(sourcePath,'utf8');
  assert.equal(source.includes('wakeQueue'),false,'The compatibility bridge must not keep a global wake/token promise gate');
  assert.equal(source.includes('releaseWake'),false,'Wake completion must not release a global token gate');
  const routes=[...source.split('static let routes: Set<String> = [')[1].split(']')[0].matchAll(/"([^"]+)"/g)].map(m=>m[1]);
  const received=[];let bridgeCalls=0;
  const server=http.createServer(async(req,res)=>{
    const chunks=[];for await(const part of req)chunks.push(part);
    const body=Buffer.concat(chunks);received.push({path:req.url,method:req.method,body});
    const metadata=req.headers['sec-fetch-site']==='same-origin'&&req.headers['sec-fetch-dest']==='empty'&&req.headers['sec-fetch-mode']==='cors';
    const isToken=req.url==='/api/hatch/token';
    if (req.url==='/api/hatch/vm/wake') await new Promise(resolve=>setTimeout(resolve,60));
    res.writeHead(isToken?401:metadata?200:403,{'Content-Type':'application/json'});
    res.end(JSON.stringify(isToken?{code:'hatch_vm_auth_no_match'}:metadata?{accepted:true}:{error:'Forbidden'}));
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const origin=`http://127.0.0.1:${server.address().port}`;
  const context={Request,Response,Headers,URL,AbortController,DOMException,Uint8Array,btoa,atob,setTimeout,clearTimeout,fetch,location:new URL(origin),webkit:{messageHandlers:{shellAuthFetch:{async postMessage(m){
    bridgeCalls++;const response=await fetch(m.url,{method:m.method,headers:{...m.headers,'Sec-Fetch-Site':'same-origin','Sec-Fetch-Mode':'cors','Sec-Fetch-Dest':'empty'},body:Buffer.from(m.body,'base64')});
    return {status:response.status,statusText:response.statusText,url:m.url,headers:[...response.headers],body:Buffer.from(await response.arrayBuffer()).toString('base64')};
  }}}}};
  context.window=context;context.top=context;vm.createContext(context);
  const script=source.split('static let fetchScript = #"""')[1].split('"""#')[0];
  vm.runInContext(script.replace('__LEGACY_AUTH_ORIGIN__',JSON.stringify(origin)).replace('__LEGACY_AUTH_ROUTES__',JSON.stringify(routes)),context);
  try{
    // Synthetic transport-only bytes, deliberately unrelated to captured credentials.
    const body='{"fixture":"字节+/=","attempt":1}';
    const wakePending=context.fetch(origin+'/api/hatch/vm/wake',{method:'POST',headers:{'Content-Type':'application/json'},body});
    await new Promise(resolve=>setTimeout(resolve,10));
    const tokenPending=context.fetch(origin+'/api/hatch/token',{method:'POST',body:'{}'});
    const earlyToken=await Promise.race([tokenPending.then(()=>true),new Promise(resolve=>setTimeout(()=>resolve(false),25))]);
    assert.equal(earlyToken,false,'Token must wait while an active VM wake is in flight');
    const wake=await wakePending;
    assert.equal(wake.status,200,'Exact VM wake POST must receive existing compatibility metadata');
    assert.equal((await wake.json()).accepted,true);assert.equal(received[0].body.toString(),body);
    const token=await tokenPending;
    assert.equal(token.status,401,'A downstream VM mismatch must remain a real failure');
    assert.equal((await token.json()).code,'hatch_vm_auth_no_match');
    const before=bridgeCalls;
    for(const url of ['/api/hatch/vm/wake-extra','/api/hatch/vm/delete'])await context.fetch(origin+url,{method:'POST',body:'{}'});
    await context.fetch(origin+'/api/hatch/vm/wake');
    assert.equal(bridgeCalls,before,'Neighbor routes and methods must retain original transport');
    const abort=new AbortController();abort.abort();
    await assert.rejects(context.fetch(origin+'/api/hatch/vm/wake',{method:'POST',body,signal:abort.signal}),e=>e.name==='AbortError');
    assert.equal(bridgeCalls,before,'Cancelled wake must not be sent');
    assert.equal(received.filter(r=>r.path==='/api/hatch/vm/wake'&&r.method==='POST').length,1,'The bridge must not add wake retries');
    console.log('PASS: exact wake POST metadata and bytes; token401 preserved; no adjacent route widening or replay');
  }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
}
main().catch(error=>{console.error(error);process.exitCode=1;}).finally(()=>clearTimeout(timeout));
