import vocabulary from './publicGuideVocabulary.json' with {type:'json'};
import {TOPICS,parseIntent,type Input,type Intent} from './contracts.ts';
const signalNames=new Set(Object.keys(vocabulary.signals));
const domainNames=new Set(['facility','beds','pricing','fleet','schedule','approval','visit','support','payments','settings','requests','dispatch','tracking']);
export const GUIDE_ROLES=new Set(['admin','org_admin','provider','dispatcher','viewer','sponsor']);
// The real session path accepts only public vocabulary codes, never user text.
// The provider cannot receive record IDs, actor identity, locations or raw phrases.
export function parseLiveGuideInput(value:unknown):Input|null{
 if(!value||typeof value!=='object'||Array.isArray(value))return null;
 const obj=value as Record<string,unknown>;
 if(Object.keys(obj).sort().join(',')!=='activeTopic,signals,version'||obj.version!==vocabulary.version||!Array.isArray(obj.signals)||obj.signals.length<1||obj.signals.length>12||typeof obj.activeTopic!=='string'||![...TOPICS,'none'].includes(obj.activeTopic as any))return null;
 if(obj.signals.some(signal=>typeof signal!=='string'||!signalNames.has(signal))||new Set(obj.signals).size!==obj.signals.length||obj.signals.includes('negative')||!obj.signals.some(signal=>domainNames.has(signal)))return null;
 return {question:'Public workspace intent signals: '+obj.signals.join(', '),context:'guide',activeGroup:'auto',activeTopic:obj.activeTopic as Input['activeTopic']};
}
export function guideResultOnly(value:Intent|null):Intent|null{
 const validated=parseIntent(value);
 return validated?.kind==='guide'||validated?.kind==='unsupported'?validated:null;
}
