// Ivi interprets synthetic workspace questions. This contract has no record IDs,
// queries, executable paths, clinical payloads, or mutation capability.
export const TOPICS = ["add-hospital","beds","pricing","fleet","schedules","approvals","visits","support","payments","settings","requests","dispatch","map"] as const;
export const ACTIONS = ["oldest","wait","why","rest","inspect","open","assign"] as const;
export const GROUPS = ["requests","approvals","auto"] as const;
export type Topic = typeof TOPICS[number];
export type Intent = {
  kind: "review" | "guide" | "unsupported";
  topic: Topic | "none";
  action: typeof ACTIONS[number] | "none";
  group: typeof GROUPS[number];
  ordinal: number;
};
export type Input = { question: string; context: "review" | "guide"; activeGroup: typeof GROUPS[number]; activeTopic: Topic | "none"; };
const member = (values: readonly string[], x: unknown) => typeof x === "string" && values.includes(x);
const exact = (v: unknown, keys: string[]): v is Record<string,unknown> => !!v && typeof v==="object" && !Array.isArray(v) && Object.keys(v).length===keys.length && keys.every(k=>Object.hasOwn(v,k));
export const SCHEMA = {type:"object",additionalProperties:false,required:["kind","topic","action","group","ordinal"],properties:{
  kind:{type:"string",enum:["review","guide","unsupported"]},topic:{type:"string",enum:[...TOPICS,"none"]},
  action:{type:"string",enum:[...ACTIONS,"none"]},group:{type:"string",enum:GROUPS},ordinal:{type:"integer",minimum:-1,maximum:3},
}} as const;
// Strict provider schema represents the legal combinations, not just field types.
const branch=(kind:string,topic:readonly string[],action:readonly string[],group:readonly string[],ordinal:readonly number[])=>({
  type:"object",additionalProperties:false,required:["kind","topic","action","group","ordinal"],properties:{
    kind:{type:"string",enum:[kind]},topic:{type:"string",enum:topic},action:{type:"string",enum:action},group:{type:"string",enum:group},ordinal:{type:"integer",enum:ordinal},
  },
});
export const OPENAI_SCHEMA={type:"object",additionalProperties:false,required:["intent"],properties:{intent:{anyOf:[
  branch("review",["none"],["oldest","wait","why","rest","assign"],GROUPS,[-1]),
  branch("review",["none"],["inspect","open"],GROUPS,[-1,0,1,2,3]),
  branch("guide",TOPICS,["none"],["auto"],[-1]),
  branch("unsupported",["none"],["none"],["auto"],[-1]),
]}}} as const;
export function parseOpenAIIntent(value:unknown):Intent|null{
  return exact(value,["intent"])?parseIntent(value.intent):null;
}
export function parseInput(v: unknown): Input | null {
  if(!exact(v,["question","context","activeGroup","activeTopic"]))return null;
  if(typeof v.question!=="string"||!v.question.trim()||v.question.length>160||!member(["review","guide"],v.context)||!member(GROUPS,v.activeGroup)||!member([...TOPICS,"none"],v.activeTopic))return null;
  // Block obvious identifiers/contact details, tokens and URLs. This is not a PHI
  // detector: the endpoint must remain synthetic-only and never receive live text.
  if(/https?:\/\/|\b(?:[a-f0-9]{8}-[a-f0-9]{4}-|sk-[\w-]{8,}|[\w.+-]+@[\w.-]+\.[a-z]{2,}|\d{7,})|\b(?:bearer|password|ssn)\b/i.test(v.question))return null;
  return {question:v.question.trim(),context:v.context,activeGroup:v.activeGroup,activeTopic:v.activeTopic} as Input;
}
export function parseIntent(v: unknown): Intent | null {
  if(!exact(v,["kind","topic","action","group","ordinal"])||!member(["review","guide","unsupported"],v.kind)||!member([...TOPICS,"none"],v.topic)||!member([...ACTIONS,"none"],v.action)||!member(GROUPS,v.group)||!Number.isInteger(v.ordinal)||Number(v.ordinal)<-1||Number(v.ordinal)>3)return null;
  if(v.kind==="review"&&(v.topic!=="none"||v.action==="none"))return null;
  if(v.kind==="guide"&&(v.topic==="none"||v.action!=="none"||v.group!=="auto"||v.ordinal!==-1))return null;
  if(v.kind==="unsupported"&&(v.topic!=="none"||v.action!=="none"||v.group!=="auto"||v.ordinal!==-1))return null;
  if(!["inspect","open"].includes(String(v.action))&&v.ordinal!==-1)return null;
  return v as Intent;
}
