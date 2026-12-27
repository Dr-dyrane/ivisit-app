/* Root/operator approved linked SQL forced rollback only. No network in generator. */
import fs from 'node:fs';import assert from 'node:assert/strict';import {randomUUID,createHash} from 'node:crypto';
const dir='supabase/docs/ambulance-retirement/',run=process.argv[2]||randomUUID();
assert.match(run,/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const sha=s=>createHash('sha256').update(s).digest('hex');
const uuid=label=>{let h=createHash('md5').update(run+':'+label).digest('hex');return [h.slice(0,8),h.slice(8,12),h.slice(12,16),h.slice(16,20),h.slice(20)].join('-')};
const ids=Object.fromEntries(['own','cross','admin','driver','patient','org','org2','hospital','unit','active_unit','request','active_request','assignment'].map(k=>[k,uuid(k)]));
const q=k=>"'"+ids[k]+"'::uuid";const arr=ks=>ks.map(q).join(',');
const candidate=fs.readFileSync(dir+'AMBULANCE_RETIREMENT_RELEASE_CANDIDATE.sql','utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const baseline={
 'nearby_ambulances(double precision,double precision,integer)':'ab42eab9d546431dfb61f33299f4cb92',
 'ambulance_dispatch_readiness_snapshot(uuid,uuid)':'5c938761ed79a13002661acd6a432ca8',
 'staff_ambulance_responder(uuid,uuid)':'d68306d08ecbb4ba5b752c9c39862323',
 'offer_responder_assignment(uuid,uuid,uuid,text)':'076536b6950554058ed1d61eade586d0'
};
const guard=`current_user IS DISTINCT FROM 'postgres'
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.ambulances'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR to_regprocedure('public.retire_ambulance(uuid,timestamptz)') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='ambulances' AND column_name='retired_at')
 OR NOT has_table_privilege('authenticated','public.ambulances','DELETE')
 OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>11
 ${Object.entries(baseline).map(([sig,hash])=>"OR md5(pg_get_functiondef('public."+sig+"'::regprocedure)) IS DISTINCT FROM '"+hash+"'").join('\n ')}`;
const fixture=`DO $fixture$
DECLARE a uuid:=${q('own')}; other_actor uuid:=${q('cross')}; platform uuid:=${q('admin')}; driver uuid:=${q('driver')}; patient uuid:=${q('patient')};
 o uuid:=${q('org')}; other_org uuid:=${q('org2')}; h uuid:=${q('hospital')}; u uuid:=${q('unit')}; active_unit uuid:=${q('active_unit')};
 hist uuid:=${q('request')}; active_req uuid:=${q('active_request')}; assignment uuid:=${q('assignment')};
 r jsonb; expected timestamptz; staff uuid; caught boolean;
BEGIN
 INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
 SELECT x,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',x::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false FROM unnest(ARRAY[a,other_actor,platform,driver,patient]) x;
 INSERT INTO public.organizations(id,name,organization_type,verification_status,is_active) VALUES(o,'Disposable ambulance org ${run}','hospital','verified',true),(other_org,'Disposable other ${run}','ambulance_service','verified',true);
 UPDATE public.profiles SET role='org_admin',organization_id=o,onboarding_status='complete' WHERE id=a;
 UPDATE public.profiles SET role='org_admin',organization_id=other_org,onboarding_status='complete' WHERE id=other_actor;
 UPDATE public.profiles SET role='admin',onboarding_status='complete' WHERE id=platform;
 UPDATE public.profiles SET role='provider',provider_type='driver',organization_id=o,onboarding_status='complete' WHERE id=driver;
 UPDATE public.profiles SET role='patient',onboarding_status='complete' WHERE id=patient;
 INSERT INTO public.hospitals(id,name,address,organization_id) VALUES(h,'Disposable fleet station ${run}','Synthetic address ${run}',o);
 INSERT INTO public.ambulances(id,hospital_id,organization_id,call_sign,type,status) VALUES(u,h,o,'Disposable unit ${run}','basic','available'),(active_unit,h,o,'Disposable blocked unit ${run}','basic','available');
 SELECT updated_at INTO expected FROM public.ambulances WHERE id=u;
 PERFORM set_config('request.jwt.claim.sub',other_actor::text,true);PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',other_actor,'role','authenticated')::text,true);
 caught:=false;BEGIN PERFORM public.retire_ambulance(u,expected);EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_CROSS_ORG';END IF;
 PERFORM set_config('request.jwt.claim.sub',patient::text,true);PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',patient,'role','authenticated')::text,true);
 caught:=false;BEGIN PERFORM public.retire_ambulance(u,expected);EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_PATIENT_RBAC';END IF;
 PERFORM set_config('request.jwt.claim.sub',a::text,true);PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
 caught:=false;BEGIN PERFORM public.retire_ambulance(u,'2000-01-01'::timestamptz);EXCEPTION WHEN serialization_failure THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_STALE';END IF;
 r:=public.staff_ambulance_responder(u,driver);staff:=(r->>'staffing_id')::uuid;
 IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION 'AMBULANCE_LINKED_STAFF';END IF;
 UPDATE public.profiles SET assigned_ambulance_id=u::text WHERE id=driver;
 -- No settlement, real payment, API call or actual patient. Only synthetic
 -- history/active-reference rows inside forced rollback; scope is our IDs.
 INSERT INTO public.emergency_requests(id,user_id,hospital_id,ambulance_id,service_type,status,payment_status)
 VALUES(hist,patient,h,u,'ambulance','completed','pending'),
       (active_req,patient,h,active_unit,'ambulance','pending_approval','pending');
 INSERT INTO public.emergency_responder_assignments(id,emergency_request_id,ambulance_id,responder_id,organization_id,status)
 VALUES(assignment,hist,u,driver,o,'completed');
 SELECT updated_at INTO expected FROM public.ambulances WHERE id=active_unit;
 caught:=false;BEGIN PERFORM public.retire_ambulance(active_unit,expected);EXCEPTION WHEN check_violation THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_ACTIVE_BLOCK';END IF;
 SELECT updated_at INTO expected FROM public.ambulances WHERE id=u;
 r:=public.retire_ambulance(u,expected);
 IF NOT (r->>'success')::boolean OR r->>'status'<>'offline' OR (r->>'released_staffing_count')::int<>1 THEN RAISE EXCEPTION 'AMBULANCE_LINKED_RETIRE';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ambulances WHERE id=u AND retired_at IS NOT NULL AND status='offline' AND profile_id IS NULL AND current_call IS NULL AND telemetry_lease_expires_at IS NULL AND organization_id=o AND hospital_id=h)
 OR NOT EXISTS(SELECT 1 FROM public.emergency_requests WHERE id=hist AND ambulance_id=u AND status='completed')
 OR NOT EXISTS(SELECT 1 FROM public.emergency_responder_assignments WHERE id=assignment AND ambulance_id=u AND status='completed')
 OR NOT EXISTS(SELECT 1 FROM public.ambulance_staff_assignments WHERE id=staff AND status='ended' AND end_reason='ambulance_retired' AND ended_by=a)
 OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=driver AND assigned_ambulance_id IS NULL)
 OR NOT EXISTS(SELECT 1 FROM public.admin_audit_log WHERE action='ambulance_retired' AND admin_id=a AND details->>'ambulance_id'=u::text)
 OR NOT EXISTS(SELECT 1 FROM public.notifications WHERE user_id=driver AND event_key='ambulance_retirement:'||u::text||':'||driver::text)
 THEN RAISE EXCEPTION 'AMBULANCE_LINKED_RETENTION';END IF;
 r:=public.retire_ambulance(u,expected);IF r->>'already_retired'<>'true' THEN RAISE EXCEPTION 'AMBULANCE_LINKED_REPLAY';END IF;
 r:=public.ambulance_dispatch_readiness_snapshot(u,NULL);IF r->>'ready'<>'false' OR NOT (r->'reasons' ? 'ambulance_retired') THEN RAISE EXCEPTION 'AMBULANCE_LINKED_READINESS';END IF;
 IF EXISTS(SELECT 1 FROM public.nearby_ambulances(0,0,50) WHERE id=u) THEN RAISE EXCEPTION 'AMBULANCE_LINKED_DISCOVERY';END IF;
 caught:=false;BEGIN PERFORM public.staff_ambulance_responder(u,driver);EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_RESTAFF';END IF;
 caught:=false;BEGIN UPDATE public.ambulances SET status='available' WHERE id=u;EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_REACTIVATE';END IF;
 caught:=false;BEGIN UPDATE public.emergency_requests SET ambulance_id=NULL WHERE id=hist;EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_HISTORY_DETACH';END IF;
 caught:=false;BEGIN DELETE FROM public.ambulances WHERE id=u;EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_DELETE';END IF;
 IF (SELECT count(*) FROM public.admin_audit_log WHERE action='ambulance_retired' AND details->>'ambulance_id'=u::text)<>1 OR
    (SELECT count(*) FROM public.notifications WHERE user_id=driver AND event_key='ambulance_retirement:'||u::text||':'||driver::text)<>1
 THEN RAISE EXCEPTION 'AMBULANCE_LINKED_DUPLICATE';END IF;
END $fixture$;`;
const sql=`-- Exact forced rollback only. Operator must confirm project ref, hashes and pre/post residue.
DO $outer$
BEGIN
 PERFORM set_config('lock_timeout','3000',true);PERFORM set_config('statement_timeout','25000',true);
 IF ${guard} THEN RAISE EXCEPTION 'AMBULANCE_LINKED_CATALOG_CHANGED';END IF;
 BEGIN
  EXECUTE $candidate$${candidate}$candidate$;
  IF NOT has_function_privilege('authenticated','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
   OR has_function_privilege('anon','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
   OR has_function_privilege('service_role','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
   OR has_table_privilege('authenticated','public.ambulances','DELETE') OR has_table_privilege('anon','public.ambulances','DELETE')
   OR has_table_privilege('service_role','public.ambulances','TRUNCATE') THEN RAISE EXCEPTION 'AMBULANCE_LINKED_GRANTS';END IF;
  EXECUTE $payload$${fixture}$payload$;
  RAISE SQLSTATE 'ZA001' USING MESSAGE='AMBULANCE_ROLLBACK_SUCCESS';
 EXCEPTION WHEN SQLSTATE 'ZA001' THEN
  IF SQLERRM<>'AMBULANCE_ROLLBACK_SUCCESS' THEN RAISE;END IF;
 END;
 IF ${guard} THEN RAISE EXCEPTION 'AMBULANCE_LINKED_ROLLBACK_SCHEMA_RESIDUE';END IF;
 RAISE EXCEPTION 'IVISIT_AMBULANCE_RETIREMENT_LINKED_ROLLBACK_PASS';
END $outer$;
`;
const actors=arr(['own','cross','admin','driver','patient']),orgs=arr(['org','org2']),units=arr(['unit','active_unit']),requests=arr(['request','active_request']);
const residue=`DO $$ DECLARE v jsonb;BEGIN SELECT jsonb_build_object(
 'auth',(SELECT count(*) FROM auth.users WHERE id IN (${actors})),
 'profiles',(SELECT count(*) FROM public.profiles WHERE id IN (${actors})),
 'orgs',(SELECT count(*) FROM public.organizations WHERE id IN (${orgs})),
 'hospitals',(SELECT count(*) FROM public.hospitals WHERE id=${q('hospital')} OR organization_id IN (${orgs})),
 'units',(SELECT count(*) FROM public.ambulances WHERE id IN (${units}) OR organization_id IN (${orgs})),
 'requests',(SELECT count(*) FROM public.emergency_requests WHERE id IN (${requests}) OR user_id IN (${actors})),
 'assignments',(SELECT count(*) FROM public.emergency_responder_assignments WHERE ambulance_id IN (${units}) OR responder_id IN (${actors})),
 'staff',(SELECT count(*) FROM public.ambulance_staff_assignments WHERE ambulance_id IN (${units}) OR responder_id IN (${actors})),
 'transitions',(SELECT count(*) FROM public.emergency_status_transitions WHERE emergency_request_id IN (${requests})),
 'visits',(SELECT count(*) FROM public.visits WHERE request_id IN (${requests}) OR user_id IN (${actors})),
 'payments',(SELECT count(*) FROM public.payments WHERE emergency_request_id IN (${requests}) OR user_id IN (${actors}) OR organization_id IN (${orgs})),
 'notifications',(SELECT count(*) FROM public.notifications WHERE user_id IN (${actors})),
 'audit',(SELECT count(*) FROM public.admin_audit_log WHERE admin_id IN (${actors}) OR details->>'ambulance_id' IN ('${ids.unit}','${ids.active_unit}')),
 'patient_wallets',(SELECT count(*) FROM public.patient_wallets WHERE user_id IN (${actors})),
 'org_wallets',(SELECT count(*) FROM public.organization_wallets WHERE organization_id IN (${orgs})),
 'mappings',(SELECT count(*) FROM public.id_mappings WHERE entity_id IN (${Object.keys(ids).map(q).join(',')})),
 'migration_count',(SELECT count(*) FROM supabase_migrations.schema_migrations),
 'retire_receiver',to_regprocedure('public.retire_ambulance(uuid,timestamptz)') IS NOT NULL,
 'retired_marker',EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='ambulances' AND column_name='retired_at')
) INTO v; RAISE EXCEPTION 'AMBULANCE_RESIDUE:%',v;END $$;`;
fs.writeFileSync(dir+'AMBULANCE_RETIREMENT_LINKED_ROLLBACK.sql',sql);fs.writeFileSync(dir+'AMBULANCE_RETIREMENT_LINKED_RESIDUE.sql',residue);
fs.writeFileSync(dir+'AMBULANCE_RETIREMENT_LINKED_MANIFEST.json',JSON.stringify({run,ids,candidateSHA256:sha(candidate),rollbackSHA256:sha(sql),baseline,syntheticOnly:true,projectRef:'dlwtcmhdzoklveihuhjf'},null,2)+'\n');
console.log('Emitted forced rollback and exact residue probe; no network.');
