import {serve} from "https://deno.land/std@0.168.0/http/server.ts";
import {getEnv} from "../_shared/env/env.ts";
import {createUserClient} from "../_shared/supabase/clients.ts";
import {getAuthorizationHeader} from "../_shared/http/request.ts";
import {createHandler} from "./handler.ts";
import {interpret} from "./provider.ts";
import {authenticatePreview} from "./previewAuth.ts";
import {GUIDE_ROLES,parseLiveGuideInput,guideResultOnly} from "./liveGuideContract.ts";
import {createPublicGuideCache} from "./publicGuideCache.ts";
// Disabled by default; only explicitly allowlisted synthetic test accounts.
// No live records, service-role key or mutation authority.
const tokenHash=getEnv("IVI_SYNTHETIC_TOKEN_HASH"),expires=getEnv("IVI_SYNTHETIC_TOKEN_EXPIRES");
const allowed=new Set(getEnv("IVI_SYNTHETIC_TEST_ACTORS").split(",").map(x=>x.trim()).filter(Boolean));
const synthetic=createHandler({
  enabled:getEnv("IVI_SYNTHETIC_ASSIST_ENABLED")==="true"&&(allowed.size>0||Boolean(tokenHash&&expires)),
  allowedOrigin:getEnv("IVI_SYNTHETIC_ASSIST_ORIGIN"),
  async authenticate(req){
    const machine=await authenticatePreview(req,tokenHash,expires);if(machine)return machine;
    const header=getAuthorizationHeader(req);if(!/^Bearer\s+\S+$/i.test(header))return null;
    const {data,error}=await createUserClient(header).auth.getUser();
    return !error&&data?.user?.id&&allowed.has(data.user.id)?data.user.id:null;
  },
  interpret:(input,signal,progress,diagnostic)=>interpret(input,getEnv,signal,fetch,progress,diagnostic),
});

// Independent, disabled-by-default real-session guide suggestion path.
// No clinical or operational record reads, writes, or service role.
const liveOrigin=getEnv("IVI_LIVE_GUIDE_ORIGIN");
const liveRelease=getEnv("IVI_LIVE_GUIDE_RELEASE_ENABLED")==="true";
const liveTestActors=new Set(getEnv("IVI_LIVE_GUIDE_TEST_ACTORS").split(",").map(x=>x.trim()).filter(Boolean));
const liveTestExpires=getEnv("IVI_LIVE_GUIDE_TEST_EXPIRES");
const liveGuide=createHandler({
 enabled:getEnv("IVI_LIVE_GUIDE_ENABLED")==="true"&&/^https:\/\/[a-z0-9.-]+$/.test(liveOrigin),
 allowedOrigin:liveOrigin,mode:"live-guide",parse:parseLiveGuideInput,filter:guideResultOnly,
 async authenticate(req){
    const header=getAuthorizationHeader(req);if(!/^Bearer\s+\S+$/i.test(header))return null;
    const client=createUserClient(header);const {data,error}=await client.auth.getUser();
    if(error||!data?.user?.id)return null; if(!liveRelease&&(!liveTestActors.has(data.user.id)||!Number.isFinite(Date.parse(liveTestExpires))||Date.parse(liveTestExpires)<=Date.now()))return null;
    const {data:profile,error:profileError}=await client.from("profiles").select("role,staff_departed_at").eq("id",data.user.id).maybeSingle();
    if(profileError)throw profileError;
    return profile?.staff_departed_at===null&&GUIDE_ROLES.has(profile.role)?data.user.id:null;
 },
 interpret:createPublicGuideCache((input,signal,progress,diagnostic)=>interpret(input,getEnv,signal,fetch,progress,diagnostic,true)),
});
serve(req=>req.headers.get("origin")===liveOrigin&&liveOrigin?liveGuide(req):synthetic(req));
