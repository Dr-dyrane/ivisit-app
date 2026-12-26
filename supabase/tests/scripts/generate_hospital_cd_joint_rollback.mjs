/* Root-only rollback proof generator. Never connects remotely.
 * Re-run after accepted money fence donor; provisional until then.
 */
import fs from 'node:fs';import assert from 'node:assert/strict';import {randomUUID,createHash} from 'node:crypto';
const docs='supabase/docs/', base=docs+'HOSPITAL_CD_JOINT_NARROW_LINKED_ROLLBACK';
const runTag=process.argv[2]||randomUUID();assert.match(runTag,/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const read=p=>fs.readFileSync(p,'utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const candidate=read(docs+'HOSPITAL_CD_JOINT_NARROW_CANDIDATE.sql');
const fixture=read('supabase/tests/scripts/hospital_create_narrow_release_fixture.sql');
const start=fixture.indexOf('DO $fixture$'),end=fixture.lastIndexOf('END $fixture$;')+'END $fixture$;'.length;
assert(start>=0&&end>start);
let body=fixture.slice(start,end);
body=body.replace('duplicate_tag text:=run_tag; caught boolean;', 'duplicate_tag text:=run_tag; caught boolean; new_id uuid; retirement_token uuid:=gen_random_uuid(); approval jsonb;');
body=body.replace('  RAISE NOTICE', `
  -- Fresh synthetic unused facility, not a historical or patient-linked record.
  PERFORM set_config('request.jwt.claim.sub',a::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
  p:='onboarding/'||a::text||'/retire-'||duplicate_tag||'.pdf';
  INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents',p,'{"mimetype":"application/pdf","size":30}');
  r:=public.request_additional_hospital(o,NULL,'Disposable joint retirement '||duplicate_tag,'Synthetic retirement address',-72.145904,43.421074,
    jsonb_build_array(jsonb_build_object('storagePath',p,'originalName','fixture.pdf','documentType','license')));
  new_id:=(r->>'facilityId')::uuid;
  IF r->>'outcome'<>'verification_pending' THEN RAISE EXCEPTION 'JOINT_CREATE_ASSERTION'; END IF;
  r:=public.request_hospital_retirement_review(new_id,o,retirement_token,'synthetic unused facility');
  IF r->>'state'<>'pending' THEN RAISE EXCEPTION 'JOINT_REQUEST_ASSERTION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.list_hospital_retirement_reviews() WHERE request_id=retirement_token AND NOT approval_available)
     THEN RAISE EXCEPTION 'JOINT_OWNER_QUEUE_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.approve_hospital_retirement_review(new_id,retirement_token,'synthetic forbidden');
  EXCEPTION WHEN insufficient_privilege THEN caught:=true; END;
  IF NOT caught THEN RAISE EXCEPTION 'JOINT_OWNER_APPROVAL_ASSERTION'; END IF;
  PERFORM set_config('request.jwt.claim.sub',platform::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',platform,'role','authenticated')::text,true);
  IF NOT EXISTS(SELECT 1 FROM public.list_hospital_retirement_reviews() WHERE request_id=retirement_token AND approval_available)
     THEN RAISE EXCEPTION 'JOINT_PLATFORM_QUEUE_ASSERTION'; END IF;
  approval:=public.approve_hospital_retirement_review(new_id,retirement_token,'synthetic verified');
  IF approval->>'state'<>'retired' OR (approval->>'request_id')::uuid<>retirement_token
     THEN RAISE EXCEPTION 'JOINT_APPROVE_ASSERTION: %',approval; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=new_id AND retired_at IS NOT NULL AND status='offline' AND NOT booking_eligible AND NOT dispatch_eligible AND NOT emergency_eligible)
     THEN RAISE EXCEPTION 'JOINT_MARKER_ASSERTION'; END IF;
  IF EXISTS(SELECT 1 FROM public.list_hospital_retirement_reviews() WHERE request_id=retirement_token)
     THEN RAISE EXCEPTION 'JOINT_RESOLUTION_ASSERTION'; END IF;
  approval:=public.approve_hospital_retirement_review(new_id,retirement_token,'synthetic replay');
  IF approval->>'idempotent'<>'true' THEN RAISE EXCEPTION 'JOINT_REPLAY_ASSERTION'; END IF;
  PERFORM set_config('request.jwt.claim.sub',a::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
  IF NOT EXISTS(SELECT 1 FROM public.search_additional_hospital_candidates(o,'Disposable joint retirement '||duplicate_tag) WHERE id=new_id AND action='unavailable')
     THEN RAISE EXCEPTION 'JOINT_RETIRED_SEARCH_ASSERTION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.organization_verification_documents WHERE facility_id=new_id AND storage_path=p)
     THEN RAISE EXCEPTION 'JOINT_RETAINED_EVIDENCE_ASSERTION'; END IF;
  RAISE NOTICE`);
assert(body.includes('JOINT_RETAINED_EVIDENCE_ASSERTION'));
const sql=`-- ROOT OPERATOR ONLY. FORCED ROLLBACK ONLY; reviewed joint candidate.
-- Explicit linked project verification, no parallel schema operations; abort on any failure.
DO $outer$
BEGIN
 PERFORM set_config('ivisit.create_fixture_run','${runTag}',true);
 PERFORM set_config('lock_timeout','3000',true);
 PERFORM set_config('statement_timeout','25000',true);
 BEGIN
 EXECUTE $candidate$${candidate}$candidate$;
 EXECUTE $fixture_payload$${body}$fixture_payload$;
 RAISE SQLSTATE 'ZC002' USING MESSAGE='JOINT_DISPOSABLE_SUBTRANSACTION_PASSED';
 EXCEPTION WHEN SQLSTATE 'ZC002' THEN
 IF SQLERRM<>'JOINT_DISPOSABLE_SUBTRANSACTION_PASSED' THEN RAISE; END IF;
 END;
 IF to_regprocedure('public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)') IS NOT NULL
 OR to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NOT NULL
 OR to_regprocedure('public.search_additional_hospital_candidates(uuid,text)') IS NOT NULL
 OR to_regprocedure('public.list_hospital_retirement_reviews()') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='hospitals' AND column_name IN ('retired_at','management_activation_pending'))
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='organization_facility_claims' AND column_name='additional_facility_claim')
 OR md5(pg_get_functiondef('public.review_console_facility_claim(uuid,text,text)'::regprocedure))<>'0dbc5b0677d53b0110bd9fae3cd4e9df'
 OR md5(pg_get_functiondef('public.delete_hospital_by_admin(uuid)'::regprocedure))<>'d39bb9026c50cae34133046ae4cea571'
 THEN RAISE EXCEPTION 'JOINT_ROLLBACK_RESIDUE_ASSERTION'; END IF;
 RAISE EXCEPTION 'IVISIT_HOSPITAL_CD_LINKED_ROLLBACK_PASS';
END $outer$;
`;
fs.writeFileSync(base+'.sql',sql);
const digest=s=>createHash('sha256').update(s).digest('hex');
const uuid=label=>{const h=createHash('md5').update(runTag+':'+label).digest('hex');return h.slice(0,8)+'-'+h.slice(8,12)+'-'+h.slice(12,16)+'-'+h.slice(16,20)+'-'+h.slice(20);};
const actors=['actor','platform','other_actor'].map(uuid),orgs=['org','other_org'].map(uuid);
const q=ids=>ids.map(id=>"'"+id+"'::uuid").join(',');
fs.writeFileSync(base+'_RESIDUE.sql',`SELECT jsonb_build_object(
 'auth_users',(SELECT count(*) FROM auth.users WHERE id IN (${q(actors)})),
 'profiles',(SELECT count(*) FROM public.profiles WHERE id IN (${q(actors)})),
 'organizations',(SELECT count(*) FROM public.organizations WHERE id IN (${q(orgs)})),
 'hospitals',(SELECT count(*) FROM public.hospitals WHERE organization_id IN (${q(orgs)}) OR name LIKE '%${runTag}%'),
 'claims',(SELECT count(*) FROM public.organization_facility_claims WHERE organization_id IN (${q(orgs)})),
 'evidence',(SELECT count(*) FROM public.organization_verification_documents WHERE organization_id IN (${q(orgs)})),
 'storage_metadata',(SELECT count(*) FROM storage.objects WHERE bucket_id='documents' AND name LIKE '%${runTag}%'),
 'audit',(SELECT count(*) FROM public.admin_audit_log WHERE admin_id IN (${q(actors)}) OR details->>'organization_id' IN (${orgs.map(x=>"'"+x+"'").join(',')})),
 'create_receiver',to_regprocedure('public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)') IS NOT NULL,
 'retire_receiver',to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NOT NULL
) AS hospital_cd_rollback_residue;
`);
fs.writeFileSync(base+'_MANIFEST.json',JSON.stringify({runTag,actors,organizations:orgs,candidateSHA256:digest(candidate),rollbackSHA256:digest(sql),syntheticOnly:true,linkedProofPending:true},null,2)+'\n');
console.log('Emitted rollback-only SQL, no connections.');
