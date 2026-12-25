import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { getEnv } from "../../_shared/env/env.ts";
import { createServiceClient } from "../../_shared/supabase/clients.ts";
import { createStripeClient } from "../../_shared/payments/stripe.ts";
import { jsonResponse } from "../../_shared/http/cors.ts";
import { reconcileCardBed } from "../../_shared/payments/cardBedReconciliation.ts";

const equalSecret = async (a:string,b:string) => {
  const enc = new TextEncoder();
  const x = new Uint8Array(await crypto.subtle.digest("SHA-256",enc.encode(a)));
  const y = new Uint8Array(await crypto.subtle.digest("SHA-256",enc.encode(b)));
  let mismatch=0; for(let i=0;i<x.length;i++) mismatch|=x[i]^y[i];
  return mismatch===0;
};
serve(async req => {
  if(req.method!=="POST") return jsonResponse({error:"Method not allowed"},{status:405});
  const expected=getEnv("IVISIT_BED_RECONCILIATION_SECRET");
  const provided=req.headers.get("Authorization")?.replace(/^Bearer /,"")||"";
  if(!expected||!provided||!(await equalSecret(expected,provided))) return jsonResponse({error:"Unauthorized"},{status:401});
  try{
    const admin=createServiceClient(),stripe=createStripeClient();
    const {data,error}=await admin.rpc("list_card_bed_reconciliations",{p_limit:25});
    if(error)throw new Error("Could not list pending reconciliations");
    const states:Record<string,number>={}; let failed=0;
    for(const row of data||[]){
      try{
        const result=await reconcileCardBed(admin,stripe,row.intent_id);
        states[result.state]=(states[result.state]||0)+1;
      }catch{
        failed++; // Only aggregate diagnostic; never log provider payloads or payment identifiers.
      }
    }
    return jsonResponse({checked:data?.length||0,states,failed},{status:failed?503:200});
  }catch{
    return jsonResponse({error:"Reconciliation unavailable"},{status:503});
  }
});
