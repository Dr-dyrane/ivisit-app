import {guideResultOnly,parseLiveGuideInput} from './liveGuideContract.ts';
import type {Input,Intent} from './contracts.ts';

type Interpreter=(input:Input,signal:AbortSignal,progress:(stage:'interpreting'|'fallback')=>void,diagnostic:(code:string)=>void)=>Promise<Intent|null>;
const prefix='Public workspace intent signals: ';
// Cache only the exact public vocabulary accepted by the real guide contract.
// No raw text, user/session identity, permission, record data, or action result.
function publicKey(input:Input):string|null {
  if(input.context!=='guide'||input.activeGroup!=='auto'||!input.question.startsWith(prefix))return null;
  const candidate=parseLiveGuideInput({version:1,signals:input.question.slice(prefix.length).split(', '),activeTopic:input.activeTopic});
  if(!candidate||candidate.question!==input.question)return null;
  return JSON.stringify([candidate.activeTopic,candidate.question]);
}

// Per-instance bounded TTL + LRU. Authentication and request quotas are still
// checked by createHandler before this wrapper is ever called. Cache misses
// are independent; sharing pending requests would couple different abort signals.
export function createPublicGuideCache(interpret:Interpreter,{now=Date.now,ttlMs=120000,maxEntries=128}={}) :Interpreter {
  const cache=new Map<string,{intent:Intent;expiresAt:number}>();
  return async(input,signal,progress,diagnostic)=>{
    if(signal.aborted)return null;
    const key=publicKey(input);
    if(!key)return null;
    const at=now();
    for(const [k,value] of cache)if(value.expiresAt<=at)cache.delete(k);
    const hit=cache.get(key);
    if(hit){cache.delete(key);cache.set(key,hit);return {...hit.intent};}
    const result=guideResultOnly(await interpret(input,signal,progress,diagnostic));
    if(signal.aborted)return null;
    // Avoid sticky false negatives or masking provider/contract errors.
    if(result?.kind==='guide'&&maxEntries>0&&ttlMs>0){
      cache.delete(key);cache.set(key,{intent:{...result},expiresAt:now()+ttlMs});
      while(cache.size>maxEntries){const oldest=cache.keys().next();if(oldest.done)break;cache.delete(oldest.value);}
    }
    return result?{...result}:null;
  };
}
