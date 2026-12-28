import test from 'node:test';
import assert from 'node:assert/strict';
import {createPublicGuideCache} from './publicGuideCache.ts';
import {parseLiveGuideInput,guideResultOnly} from './liveGuideContract.ts';
import {createHandler} from './handler.ts';
import type {Input,Intent} from './contracts.ts';
const guide:Intent={kind:'guide',topic:'fleet',action:'none',group:'auto',ordinal:-1};
const unsupported:Intent={kind:'unsupported',topic:'none',action:'none',group:'auto',ordinal:-1};
const raw=(signals=['find','fleet'],activeTopic='none')=>({version:1,signals,activeTopic});
const input=(signals?:string[],activeTopic?:string)=>parseLiveGuideInput(raw(signals,activeTopic))!;
const run=(fn:ReturnType<typeof createPublicGuideCache>,i=input(),signal=new AbortController().signal)=>fn(i,signal,()=>{},()=>{});
test('exact public signal keys reuse a valid guide briefly; topic and order remain distinct',async()=>{
 let calls=0,clock=0;
 const fn=createPublicGuideCache(async()=>{calls++;return guide;},{now:()=>clock,ttlMs:100,maxEntries:5});
 const first=await run(fn);assert.deepEqual(first,guide);first!.topic='map';
 assert.deepEqual(await run(fn),guide);assert.equal(calls,1);
 await run(fn,input(['fleet','find']));await run(fn,input(undefined,'map'));assert.equal(calls,3);
 clock=100;await run(fn);assert.equal(calls,4);
});
test('LRU has a hard bound and never extends the expiry on a hit',async()=>{
 let calls=0,clock=0;
 const fn=createPublicGuideCache(async()=>{calls++;return guide;},{now:()=>clock,ttlMs:100,maxEntries:2});
 await run(fn);await run(fn,input(undefined,'map'));await run(fn);await run(fn,input(undefined,'beds'));
 await run(fn);assert.equal(calls,3);
 await run(fn,input(undefined,'map'));assert.equal(calls,4);
 clock=99;await run(fn,input(undefined,'map'));assert.equal(calls,4);
 clock=100;await run(fn,input(undefined,'map'));assert.equal(calls,5);
});
test('raw, negative, mutation, invalid and unsupported results never enter the cache',async()=>{
 let calls=0;
 const results=[null,unsupported,{...guide,action:'open'} as Intent,guide];
 const fn=createPublicGuideCache(async()=>{return calls<results.length?results[calls++]:guide;});
 for(const invalid of [{...input(),question:'private patient data'},{...input(),question:'Public workspace intent signals: find, private'}, {...input(),question:'Public workspace intent signals: find, negative, fleet'}, {...input(),context:'review'} as Input])assert.equal(await run(fn,invalid),null);
 assert.equal(calls,0);
 assert.equal(await run(fn),null);assert.deepEqual(await run(fn),unsupported);assert.equal(await run(fn),null);assert.deepEqual(await run(fn),guide);assert.deepEqual(await run(fn),guide);assert.equal(calls,4);
});
test('a stopped request cannot populate cache or return a late result',async()=>{
 let calls=0;const controller=new AbortController();
 const fn=createPublicGuideCache(async()=>{calls++;if(calls===1)controller.abort();return guide;});
 assert.equal(await run(fn,input(),controller.signal),null);assert.equal(await run(fn,input(),controller.signal),null);
 assert.deepEqual(await run(fn),guide);assert.equal(calls,2);
});
test('every hit still rechecks authentication, role and request quota; headers remain no-store',async()=>{
 let calls=0,checks=0,revoked=false;
 const origin='https://console.example.invalid';
 const handler=createHandler({enabled:true,mode:'live-guide',allowedOrigin:origin,parse:parseLiveGuideInput,filter:guideResultOnly,
   authenticate:async(req)=>{checks++;return !revoked&&req.headers.get('authorization')==='Bearer fixture'?'fixture':null;},
   interpret:createPublicGuideCache(async()=>{calls++;return guide;})});
 const req=(authorization='Bearer fixture',body=raw())=>new Request('https://example.invalid/ivi-intent',{method:'POST',headers:{origin,authorization,'x-ivi-preview':'live-guide'},body:JSON.stringify(body)});
 const response=await handler(req());assert.equal(response.headers.get('cache-control'),'no-store');assert.match(await response.text(),/"topic":"fleet"/);
 assert.equal((await handler(req('Bearer denied'))).status,401);
 revoked=true;assert.equal((await handler(req())).status,401);revoked=false;
 assert.equal((await handler(req('Bearer fixture',{...raw(),question:'private'} as any))).status,400);
 for(let i=0;i<5;i++)assert.match(await (await handler(req())).text(),/"topic":"fleet"/);
 assert.equal((await handler(req())).status,429);assert.equal(calls,1);assert.equal(checks,10);
});

test('separate authorized operators share only static guidance, not authorization or quotas',async()=>{
 let calls=0;const origin='https://console.example.invalid';const active=new Set(['alpha','beta']);
 const handler=createHandler({enabled:true,mode:'live-guide',allowedOrigin:origin,parse:parseLiveGuideInput,filter:guideResultOnly,
  authenticate:async(req)=>{const actor=req.headers.get('authorization')?.slice(7);return actor&&active.has(actor)?actor:null;},
  interpret:createPublicGuideCache(async()=>{calls++;return guide;})});
 const req=(actor:string)=>new Request('https://example.invalid/ivi-intent',{method:'POST',headers:{origin,authorization:'Bearer '+actor,'x-ivi-preview':'live-guide'},body:JSON.stringify(raw())});
 for(let i=0;i<6;i++)assert.match(await (await handler(req('alpha'))).text(),/"topic":"fleet"/);
 assert.equal((await handler(req('alpha'))).status,429);
 assert.match(await (await handler(req('beta'))).text(),/"topic":"fleet"/);
 assert.equal(calls,1);active.delete('beta');assert.equal((await handler(req('beta'))).status,401);
});
