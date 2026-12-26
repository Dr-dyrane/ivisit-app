import fs from 'node:fs';import assert from 'node:assert/strict';import {createHash} from 'node:crypto';
const root='supabase/', docs=root+'docs/',out=docs+'hospital-cd-release/';
const read=p=>fs.readFileSync(p,'utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const original=read(docs+'HOSPITAL_CD_JOINT_NARROW_CANDIDATE.sql');
const replace=(s,a,b)=>{assert(s.includes(a),a);return s.replace(a,b);};
let stage=replace(original,"COALESCE(p.role='admin' AND h.organization_id=","COALESCE(p.role='admin' AND has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE') AND h.organization_id=");
stage+=`
-- Phase 1 must commit atomically with this revoke. Never expose final approval before Edge rollout.
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
DO $rollout$ BEGIN
 IF has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR has_function_privilege('anon','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR has_function_privilege('service_role','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR EXISTS(SELECT 1 FROM public.hospitals WHERE retired_at IS NOT NULL)
 THEN RAISE EXCEPTION 'HOSPITAL_CD_PHASE1_NOT_CLOSED'; END IF;
END $rollout$;
`;
const phase2=`-- ROOT-ONLY PHASE 2: execute only AFTER exact deployed Edge discovery suppression + auth/Storage proof.
-- Never run as part of phase 1 db push. Use exact app-owned project reference.
DO $rollout$ BEGIN
 IF current_user IS DISTINCT FROM 'postgres'
 OR to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NULL
 OR to_regprocedure('public.retired_provider_discovery_ordinals(jsonb)') IS NULL
 OR has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR NOT has_function_privilege('service_role','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE')
 OR EXISTS(SELECT 1 FROM public.hospitals WHERE retired_at IS NOT NULL)
 THEN RAISE EXCEPTION 'HOSPITAL_CD_PHASE2_CATALOG_NOT_READY'; END IF;
END $rollout$;
GRANT EXECUTE ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) TO authenticated;
DO $rollout$ BEGIN
 IF NOT has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR has_function_privilege('anon','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR has_function_privilege('service_role','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 THEN RAISE EXCEPTION 'HOSPITAL_CD_PHASE2_PERMISSIONS'; END IF;
END $rollout$;
`;
const disable=`-- Forward emergency disable: preserve marker, audit, evidence and safeguards; no destructive rollback.
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.search_additional_hospital_candidates(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
`;
const files={'20261226061000_hospital_cd_guarded_phase1.sql':stage,'20261226062000_hospital_cd_enable_final_approval.sql':phase2,'20261226063000_hospital_cd_emergency_disable.sql':disable};
for(const [n,s] of Object.entries(files))fs.writeFileSync(out+n,s);
fs.writeFileSync(out+'MANIFEST.json',JSON.stringify({status:'not installed; root review required',phaseOrder:Object.keys(files),sha256:Object.fromEntries(Object.entries(files).map(([n,s])=>[n,createHash('sha256').update(s).digest('hex')]))},null,2)+'\n');
