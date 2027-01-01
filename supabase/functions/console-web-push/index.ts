// Isolated Console sender candidate. Requires deliberate secret configuration
// and a reviewed internal scheduler before deployment. No public send route.
import {createClient} from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";
import {deliverJobs} from "./delivery.ts";
const reply=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{"Content-Type":"application/json","Cache-Control":"no-store"}});
async function secretMatches(a:string,b:string){
 if(!a||!b)return false;
 const encode=new TextEncoder();
 const [x,y]=await Promise.all([crypto.subtle.digest("SHA-256",encode.encode(a)),crypto.subtle.digest("SHA-256",encode.encode(b))]);
 let equal=0;for(let i=0;i<32;i++)equal|=new Uint8Array(x)[i]^new Uint8Array(y)[i];return equal===0;
}
Deno.serve(async request=>{
 if(request.method!=="POST")return reply({error:"Method not allowed"},405);
 if(!await secretMatches(request.headers.get("Authorization")||"", "Bearer "+(Deno.env.get("CONSOLE_WEB_PUSH_SENDER_SECRET")||""))||
    !Deno.env.get("CONSOLE_WEB_PUSH_SENDER_SECRET"))return reply({error:"Unauthorized"},401);
 const url=Deno.env.get("SUPABASE_URL"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
 const subject=Deno.env.get("CONSOLE_WEB_PUSH_SUBJECT"),publicKey=Deno.env.get("CONSOLE_WEB_PUSH_PUBLIC_KEY"),privateKey=Deno.env.get("CONSOLE_WEB_PUSH_PRIVATE_KEY");
 if(!url||!service||!subject||!publicKey||!privateKey)return reply({error:"Not configured"},503);
 try{
  webpush.setVapidDetails(subject,publicKey,privateKey);
  const client=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
  const rpc=async (name:string,args:Record<string,unknown>)=>{const {data,error}=await client.rpc(name,args);if(error)throw new Error("Push state unavailable");return data};
  const jobs=await rpc("claim_console_web_push",{p_limit:20,p_public_key:publicKey});
  if(!Array.isArray(jobs))throw new Error("Push state unavailable");
  const totals=await deliverJobs(jobs,
    async j=>await rpc("verify_console_web_push_claim",{p_id:j.device,p_lease:j.lease,p_event:j.id})===true,
    (subscription,payload,TTL)=>webpush.sendNotification(subscription,payload,{TTL,urgency:"normal",timeout:5000}),
    j=>rpc("expire_console_web_push",{p_id:j.device,p_lease:j.lease}));
  return reply(totals);
 }catch{return reply({error:"Delivery unavailable"},503)}
});
