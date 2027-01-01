// Pure delivery adapter; caller supplies authoritative claim, scope check and transport.
export const ENDPOINT=/^https:\/\/(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9-]+\.web\.push\.apple\.com)\/[^#\s]+$/;
const UUID=/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
type Subscription={endpoint:string;keys:{p256dh:string;auth:string}};
type Job={device:string;lease:string;id:string;expires:number;subscription:Subscription;hint?:unknown};
export function validJob(job:Job,now=Date.now()) {
  return job && UUID.test(job.device)&&UUID.test(job.lease)&&UUID.test(job.id)&&
    Number.isSafeInteger(job.expires)&&job.expires>now&&job.expires<=now+300000&&
    job.subscription?.endpoint?.length<=2048&&ENDPOINT.test(job.subscription.endpoint)&&
    /^[A-Za-z0-9_-]{87}$/.test(job.subscription.keys?.p256dh||'')&&/^[A-Za-z0-9_-]{22}$/.test(job.subscription.keys?.auth||'');
}
export async function deliverJobs(
  jobs:Job[],
  verify:(j:Job)=>Promise<boolean>,
  send:(s:Subscription,payload:string,ttl:number)=>Promise<unknown>,
  expire:(j:Job)=>Promise<unknown>,
  clock=Date.now
){
 const counts={sent:0,skipped:0,expired:0,failed:0};
 // Serial bounded delivery with explicit scope recheck. Never log a secret,
 // endpoint, subscription, user id, or returned provider error body.
 for(const job of jobs.slice(0,40)){
   try{
     if(!validJob(job,clock())||!await verify(job)||job.expires<=clock()){counts.skipped++;continue;}
     const ttl=Math.floor((job.expires-clock())/1000);
     if(ttl<=0){counts.skipped++;continue;}
     await send(job.subscription,JSON.stringify({kind:'ivisit-console-v1',lease:job.lease,id:job.id,expires:job.expires,...(job.hint==='tracking'?{hint:'tracking'}:{})}),ttl);
     counts.sent++;
   }catch(error){
     const status=(error as {statusCode?:number})?.statusCode;
     if(status===404||status===410){try{await expire(job);counts.expired++;}catch{counts.failed++;}}
     else counts.failed++;
   }
 }
 return counts;
}
