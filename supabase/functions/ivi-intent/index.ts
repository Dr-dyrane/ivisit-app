import {serve} from "https://deno.land/std@0.168.0/http/server.ts";
import {getEnv} from "../_shared/env/env.ts";
import {createUserClient} from "../_shared/supabase/clients.ts";
import {getAuthorizationHeader} from "../_shared/http/request.ts";
import {createHandler} from "./handler.ts";
import {interpret} from "./provider.ts";
import {authenticatePreview} from "./previewAuth.ts";
// Disabled by default; only explicitly allowlisted synthetic test accounts.
// No live records, service-role key or mutation authority.
const tokenHash=getEnv("IVI_SYNTHETIC_TOKEN_HASH"),expires=getEnv("IVI_SYNTHETIC_TOKEN_EXPIRES");
const allowed=new Set(getEnv("IVI_SYNTHETIC_TEST_ACTORS").split(",").map(x=>x.trim()).filter(Boolean));
serve(createHandler({
  enabled:getEnv("IVI_SYNTHETIC_ASSIST_ENABLED")==="true"&&(allowed.size>0||Boolean(tokenHash&&expires)),
  allowedOrigin:getEnv("IVI_SYNTHETIC_ASSIST_ORIGIN"),
  async authenticate(req){
    const machine=await authenticatePreview(req,tokenHash,expires);if(machine)return machine;
    const header=getAuthorizationHeader(req);if(!/^Bearer\s+\S+$/i.test(header))return null;
    const {data,error}=await createUserClient(header).auth.getUser();
    return !error&&data?.user?.id&&allowed.has(data.user.id)?data.user.id:null;
  },
  interpret:(input,signal,progress,diagnostic)=>interpret(input,getEnv,signal,fetch,progress,diagnostic),
}));
