import {parseInput,type Input,type Intent} from "./contracts.ts";
type Dependencies={enabled:boolean;allowedOrigin:string;mode?:"synthetic"|"live-guide";parse?:(value:unknown)=>Input|null;filter?:(value:Intent|null)=>Intent|null;authenticate:(req:Request)=>Promise<string|null>;interpret:(input:Input,signal:AbortSignal,progress:(stage:"interpreting"|"fallback")=>void,diagnostic:(code:string)=>void)=>Promise<Intent|null>};
export function createHandler(deps:Dependencies){
  // Per-instance rate limit plus a small global in-flight cap. No request logs.
  const slots=new Map<string,number[]>();let inFlight=0;
  return async (req:Request):Promise<Response>=>{
    const origin=req.headers.get("origin");const headers={"Access-Control-Allow-Origin":deps.allowedOrigin,"Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"authorization, content-type, apikey, x-client-info, x-ivi-preview","Cache-Control":"no-store","Vary":"Origin","X-Content-Type-Options":"nosniff"};
    const json=(status:number,code:string)=>new Response(JSON.stringify({code}),{status,headers:{...headers,"Content-Type":"application/json"}});
    if(!deps.enabled||origin!==deps.allowedOrigin)return json(403,"disabled");
    if(req.method==="OPTIONS")return new Response(null,{status:204,headers});
    if(req.method!=="POST")return json(405,"method");
    if(req.headers.get("x-ivi-preview")!==(deps.mode||"synthetic"))return json(403,"disabled");
    let actor:string|null=null;try{actor=await deps.authenticate(req);}catch{return json(503,"unavailable");}
    if(!actor)return json(401,"unauthorized");
    if(Number(req.headers.get("content-length"))>2048)return json(413,"too_large");
    let raw="";try{
      const reader=req.body?.getReader();if(!reader)return json(400,"invalid");
      const chunks:Uint8Array[]=[];let size=0;
      while(true){const part=await reader.read();if(part.done)break;size+=part.value.byteLength;if(size>2048){await reader.cancel();return json(413,"too_large");}chunks.push(part.value);}
      const combined=new Uint8Array(size);let offset=0;for(const chunk of chunks){combined.set(chunk,offset);offset+=chunk.length;}raw=new TextDecoder().decode(combined);
    }catch{return json(400,"invalid");}
    let input:Input|null;try{input=(deps.parse||parseInput)(JSON.parse(raw));}catch{return json(400,"invalid");}if(!input)return json(400,"invalid");
    const now=Date.now();for(const [id,times] of slots){const live=times.filter(t=>now-t<3600000);if(live.length)slots.set(id,live);else slots.delete(id);}
    const times=slots.get(actor)||[];
    if(times.length>=40||times.filter(t=>now-t<60000).length>=6||inFlight>=3)return json(429,"rate_limited");
    slots.set(actor,[...times,now]);inFlight++;
    const abort=new AbortController();const cancel=()=>abort.abort();req.signal.addEventListener("abort",cancel,{once:true});if(req.signal.aborted)cancel();
    const body=new ReadableStream<Uint8Array>({
      async start(stream){
        const push=(event:unknown)=>{if(!abort.signal.aborted)stream.enqueue(new TextEncoder().encode(JSON.stringify(event)+"\n"));};
        try{let reason="unavailable";let intent=await deps.interpret(input!,abort.signal,stage=>push({type:"progress",stage}),code=>{if(/^[a-z0-9_]{1,72}$/.test(code))reason=code;});if(deps.filter)intent=deps.filter(intent);push(intent?{type:"intent",intent}:{type:"unavailable",reason});}
        catch{try{push({type:"unavailable"});}catch{}}
        finally{inFlight--;req.signal.removeEventListener("abort",cancel);try{stream.close();}catch{}}
      },cancel(){abort.abort();}
    });
    return new Response(body,{headers:{...headers,"Content-Type":"application/x-ndjson"}});
  };
}
