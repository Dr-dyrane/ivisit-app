import test from "node:test";
import assert from "node:assert/strict";
import {parseInput,parseIntent} from "./contracts.ts";
import {interpret} from "./provider.ts";
import {createHandler} from "./handler.ts";
const input={question:"Which arrived before the others?",context:"review",activeGroup:"requests",activeTopic:"none"} as const;
const result={kind:"review",topic:"none",action:"oldest",group:"requests",ordinal:-1} as const;
test("contract blocks extra keys, contact details, IDs, and invented action",()=>{
  assert.deepEqual(parseInput(input),input);
  for(const question of ["Email a@b.com","patient 123456789","https://example.com","Bearer abc"])assert.equal(parseInput({...input,question}),null);
  assert.equal(parseInput({...input,patientId:"private"}),null);
  assert.deepEqual(parseIntent(result),result);
  for(const invalid of [{...result,action:"delete"},{...result,id:"secret"},{...result,ordinal:8},{...result,action:"oldest",ordinal:1},{...result,kind:"guide"}])assert.equal(parseIntent(invalid),null);
});
test("OpenAI strict tool result is interpreted without record context or storage",async()=>{
  const calls:any[]=[];
  const transport=async(url:any,init:any)=>{calls.push([url,JSON.parse(init.body)]);return Response.json({output:[{type:"function_call",name:"interpret_console_intent",arguments:JSON.stringify({intent:result})}]});};
  assert.deepEqual(await interpret(input,(...names)=>names.includes("OPENAI_API_KEY")?"test":"",new AbortController().signal,transport as typeof fetch),result);
  assert.equal(calls.length,1);const body=calls[0][1];assert.equal(body.store,false);assert.equal(body.tools[0].strict,true);assert.equal(body.tools[0].parameters.properties.intent.anyOf.length,4);assert.deepEqual(JSON.parse(body.input[1].content),input);
});
test("invalid or injected provider result cannot execute; Anthropic fallback is checked",async()=>{
  const calls:string[]=[];const progress:string[]=[];
  const transport=async(url:any)=>{calls.push(url);return calls.length===1?Response.json({output:[{type:"function_call",name:"interpret_console_intent",arguments:JSON.stringify({intent:{...result,action:"delete"}})}]}):Response.json({content:[{type:"tool_use",name:"interpret_console_intent",input:result}]});};
  assert.deepEqual(await interpret(input,(...names)=>names.includes("IVI_ALLOW_ANTHROPIC_FALLBACK")?"true":names.some(n=>n.endsWith("API_KEY"))?"test":"",new AbortController().signal,transport as typeof fetch,stage=>progress.push(stage)),result);
  assert.equal(calls.length,2);assert.deepEqual(progress,["interpreting","fallback"]);
});
test("no provider, abort, multiple tool calls and outage yield no result",async()=>{
  const aborted=new AbortController();aborted.abort();
  const fails=async()=>{throw Error("unavailable");};
  assert.equal(await interpret(input,()=>"",new AbortController().signal,fails as typeof fetch),null);
  assert.equal(await interpret(input,()=>"key",aborted.signal,fails as typeof fetch),null);
  assert.equal(await interpret(input,()=>"key",new AbortController().signal,fails as typeof fetch),null);
  const multiple=async()=>Response.json({output:[0,1].map(()=>({type:"function_call",name:"interpret_console_intent",arguments:JSON.stringify({intent:result})}))});
  assert.equal(await interpret(input,(...names)=>names.includes("OPENAI_API_KEY")?"key":"",new AbortController().signal,multiple as typeof fetch),null);
});
test("server rejects disabled, foreign origin and denied principals before provider work; streams actual events",async()=>{
  let calls=0;
  const deps={enabled:true,allowedOrigin:"http://127.0.0.1:4899",authenticate:async(req:Request)=>req.headers.get("authorization")==="Bearer test"?"synthetic":null,interpret:async(_:any,__:any,progress:any)=>{calls++;progress("interpreting");return result;}};
  const req=(origin=deps.allowedOrigin,token="Bearer test",body:any=input)=>new Request("http://127.0.0.1:4901/ivi-intent",{method:"POST",headers:{origin,authorization:token,"x-ivi-preview":"synthetic","content-type":"application/json"},body:JSON.stringify(body)});
  assert.equal((await createHandler({...deps,enabled:false})(req())).status,403);
  const handler=createHandler(deps);
  assert.equal((await handler(req("https://bad.example"))).status,403);
  assert.equal((await handler(req(deps.allowedOrigin,"wrong"))).status,401);
  assert.equal((await handler(req(deps.allowedOrigin,"Bearer test",{...input,patientId:"secret"}))).status,400);
  assert.equal(calls,0);
  const response=await handler(req());assert.equal(response.status,200);
  const events=(await response.text()).trim().split("\n").map(JSON.parse);
  assert.deepEqual(events,[{type:"progress",stage:"interpreting"},{type:"intent",intent:result}]);assert.equal(calls,1);
  for(let i=0;i<5;i++)await (await handler(req())).text();
  assert.equal((await handler(req())).status,429);assert.equal(calls,6);
});

test("OpenAI is the exclusive default; a configured Anthropic key is not silently used",async()=>{
  const calls:string[]=[];
  const transport=async(url:any)=>{calls.push(url);return new Response("",{status:503});};
  const env=(...names:string[])=>names.some(n=>n.endsWith("API_KEY"))?"test":"";
  assert.equal(await interpret(input,env,new AbortController().signal,transport as typeof fetch),null);
  assert.deepEqual(calls,["https://api.openai.com/v1/responses"]);
});

test("synthetic machine credential expires and never confers user access",async()=>{
 const {authenticatePreview}=await import("./previewAuth.ts");
 const token="a".repeat(64),other="b".repeat(64),now=Date.now();
 const hash=Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",new TextEncoder().encode(token))),x=>x.toString(16).padStart(2,"0")).join("");
 const req=(t:string)=>new Request("https://example.invalid",{headers:{"x-ivi-synthetic-token":t}});
 const future=new Date(now+60000).toISOString();
 assert.equal(await authenticatePreview(req(token),hash,future,now),"isolated-synthetic-preview");
 assert.equal(await authenticatePreview(req(other),hash,future,now),null);
 assert.equal(await authenticatePreview(req(token),hash,new Date(now-1).toISOString(),now),null);
 assert.equal(await authenticatePreview(req(token),hash,new Date(now+86400000).toISOString(),now),null);
});

test('real-session guide only accepts enumerated public signals, never free text or records',async()=>{
 const {parseLiveGuideInput,guideResultOnly,GUIDE_ROLES}=await import('./liveGuideContract.ts');
 const body={version:1,signals:['find','change','fleet'],activeTopic:'none'};
 assert.deepEqual(parseLiveGuideInput(body),{question:'Public workspace intent signals: find, change, fleet',context:'guide',activeGroup:'auto',activeTopic:'none'});
 for(const invalid of [{...body,question:'private name'},{...body,signals:['find','private name']},{...body,signals:['find','negative','fleet']},{...body,signals:['find']},{...body,signals:['fleet','fleet']},{...body,activeTopic:'private-id'},{...body,version:2}])assert.equal(parseLiveGuideInput(invalid),null);
 assert.equal(guideResultOnly(result),null);assert.equal(guideResultOnly({...result,kind:'guide',topic:'fleet'} as any),null);
 assert.deepEqual(guideResultOnly({kind:'guide',topic:'fleet',action:'none',group:'auto',ordinal:-1}),{kind:'guide',topic:'fleet',action:'none',group:'auto',ordinal:-1});
 assert.equal(GUIDE_ROLES.has('patient'),false);
});
test('real-session receiver fails closed before model and cannot return a record action',async()=>{
 const {parseLiveGuideInput,guideResultOnly}=await import('./liveGuideContract.ts');
 let calls=0;const origin='https://console.example.invalid';
 const deps={enabled:true,allowedOrigin:origin,mode:'live-guide' as const,parse:parseLiveGuideInput,filter:guideResultOnly,authenticate:async(req:Request)=>req.headers.get('authorization')==='Bearer operator'?'fixture-operator':null,interpret:async()=>{calls++;return result;}};
 const body={version:1,signals:['find','fleet'],activeTopic:'none'};
 const req=(headers:Record<string,string>={},value:unknown=body)=>new Request('https://example.invalid/ivi-intent',{method:'POST',headers:{origin,authorization:'Bearer operator','x-ivi-preview':'live-guide',...headers},body:JSON.stringify(value)});
 const handler=createHandler(deps);
 assert.equal((await createHandler({...deps,enabled:false})(req())).status,403);
 assert.equal((await handler(req({'x-ivi-preview':'synthetic'}))).status,403);
 assert.equal((await handler(req({origin:'https://other.invalid'}))).status,403);
 assert.equal((await handler(req({authorization:'Bearer patient'}))).status,401);
 assert.equal((await handler(req({}, {...body,question:'private text'}))).status,400);
 assert.equal(calls,0);
 const response=await handler(req());assert.equal(response.status,200);assert.match(await response.text(),/"type":"unavailable"/);assert.equal(calls,1);
});

test('live provider schema offers only guide/unsupported, and no record context',async()=>{
 const {parseLiveGuideInput}=await import('./liveGuideContract.ts');
 const safe=parseLiveGuideInput({version:1,signals:['find','fleet'],activeTopic:'none'})!;
 let payload:any;const transport=async(_:any,init:any)=>{payload=JSON.parse(init.body);return Response.json({output:[{type:'function_call',name:'interpret_console_intent',arguments:JSON.stringify({intent:result})}]});};
 assert.equal(await interpret(safe,(...names)=>names.includes('OPENAI_API_KEY')?'test':'',new AbortController().signal,transport as typeof fetch,undefined,undefined,true),null);
 assert.equal(payload.tools[0].parameters.properties.intent.anyOf.length,2);
 assert.deepEqual(JSON.parse(payload.input[1].content),safe);
 assert.equal(payload.store,false);
});
