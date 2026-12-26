/* Joint Hospital C/D forward SQL candidate, not installed. Donor overlays
 * preserved independently, generated normalization exact to tested native path.
 * Exact independently-reviewed org-money overlay included.
 */
import fs from 'node:fs';import assert from 'node:assert/strict';
const docs='supabase/docs/';
const read=p=>fs.readFileSync(p,'utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const donor=name=>read(docs+'retirement-kernel/PROPOSED_HOSPITAL_RETIREMENT_'+name+'.sql');
const replace=(s,a,b)=>{assert(s.includes(a),a);return s.replace(a,b);};
const strip=s=>s.replace(/^BEGIN;\n/m,'').replace(/^SET LOCAL lock_timeout='5s';\n/m,'').replace(/^COMMIT;\s*$/m,'').replace(/DO \$\$ BEGIN\n IF current_setting\('ivisit\.retirement_disposable_fixture',true\) IS DISTINCT FROM 'yes'\n THEN RAISE EXCEPTION 'Disposable fixture required'; END IF;\nEND \$\$;\n/g,'').trim();
let request=strip(donor('REQUEST_ONLY_RELEASE_REVIEW'));
request=replace(request,` IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes' THEN
   RAISE EXCEPTION 'REVIEW ONLY: disposable fixture required';
 END IF;
`,'');
request=request.replaceAll("'hospital_retirement_review_declined','hospital_retirement_review_withdrawn'","'hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved'");
request=replace(request,"CASE WHEN action='hospital_retirement_review_declined' THEN 'declined' ELSE 'withdrawn' END","CASE WHEN action='hospital_retirement_review_approved' THEN 'retired' WHEN action='hospital_retirement_review_declined' THEN 'declined' ELSE 'withdrawn' END");
request=replace(request," IF EXISTS(SELECT 1 FROM public.admin_audit_log r WHERE r.action='hospital_retirement_review_requested'", " IF h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Already retired' USING ERRCODE='22023'; END IF;\n IF EXISTS(SELECT 1 FROM public.admin_audit_log r WHERE r.action='hospital_retirement_review_requested'");
request=replace(request,"r.created_at,r.details->>'reason',false,h.organization_id IS DISTINCT FROM (r.details->>'organization_id')::uuid",`r.created_at,r.details->>'reason',
 COALESCE(p.role='admin' AND h.organization_id=(r.details->>'organization_id')::uuid AND h.retired_at IS NULL
  AND EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=h.organization_id AND o.is_active IS TRUE AND o.verification_status='verified'),false),
 h.organization_id IS DISTINCT FROM (r.details->>'organization_id')::uuid`);
// A completed platform admin scope is server checked; owner approval stays false.
const kernel=strip(donor('UNUSED_KERNEL'));
const indirect=strip(donor('INDIRECT_FENCE'));
const zero=strip(donor('ZERO_CAPACITY_PARITY'));
const discovery=strip(donor('DISCOVERY_FENCE'));
const money=strip(donor('ORG_FINANCE_PARITY'));
const create=read(docs+'HOSPITAL_CREATE_NARROW_RELEASE_CANDIDATE.sql').trim().replaceAll('yy_guard_managed_facility_identity','yyz_guard_managed_facility_identity').replace(/(REVOKE ALL ON FUNCTION public\.(?:request_additional_hospital|search_additional_hospital_candidates)\([^;]+?\) FROM PUBLIC,anon);/g,(m,prefix)=>prefix+',service_role;');
const preflight=`-- JOINT HOSPITAL CREATE + UNUSED RETIREMENT CANDIDATE. NOT INSTALLED.
-- Root must review and execute one transaction only after joint native/linked rollback
-- overlay and exact linked rollback pass. No fixture-only GUC needed on live.
DO $catalog$
BEGIN
 IF current_user IS DISTINCT FROM 'postgres' OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.hospitals'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR md5(pg_get_functiondef('public.review_console_facility_claim(uuid,text,text)'::regprocedure))<>'0dbc5b0677d53b0110bd9fae3cd4e9df'
 OR md5(pg_get_functiondef('public.delete_hospital_by_admin(uuid)'::regprocedure))<>'d39bb9026c50cae34133046ae4cea571'
 OR to_regprocedure('public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)') IS NOT NULL
 OR to_regprocedure('public.search_additional_hospital_candidates(uuid,text)') IS NOT NULL
 OR to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NOT NULL
 OR to_regprocedure('public._retirement_lock_hospitals(uuid[])') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='hospitals' AND column_name IN ('retired_at','management_activation_pending'))
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='organization_facility_claims' AND column_name='additional_facility_claim')
 THEN RAISE EXCEPTION 'HOSPITAL_JOINT_CATALOG_CHANGED'; END IF;
END $catalog$;
`;
const postflight=`
DO $grants$ DECLARE n text; BEGIN
 FOREACH n IN ARRAY ARRAY['request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)','search_additional_hospital_candidates(uuid,text)','request_hospital_retirement_review(uuid,uuid,uuid,text)','resolve_hospital_retirement_review(uuid,uuid,text,text)','list_hospital_retirement_reviews()','approve_hospital_retirement_review(uuid,uuid,text)'] LOOP
 IF NOT has_function_privilege('authenticated','public.'||n,'EXECUTE') OR has_function_privilege('anon','public.'||n,'EXECUTE') OR has_function_privilege('service_role','public.'||n,'EXECUTE') THEN RAISE EXCEPTION 'Hospital joint RPC scope changed: %',n; END IF;
 END LOOP;
 IF NOT has_function_privilege('service_role','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE') OR has_function_privilege('authenticated','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE') OR has_function_privilege('anon','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE') THEN RAISE EXCEPTION 'Discovery scope changed'; END IF;
 IF has_function_privilege('authenticated','public.delete_hospital_by_admin(uuid)','EXECUTE') OR has_function_privilege('service_role','public.delete_hospital_by_admin(uuid)','EXECUTE') OR has_function_privilege('anon','public.delete_hospital_by_admin(uuid)','EXECUTE') THEN RAISE EXCEPTION 'Destructive receiver still exposed'; END IF;
END $grants$;
`;
const out=[preflight,request,kernel,indirect,zero,discovery,money,create,postflight].join('\n\n')+'\n';
assert(!out.includes("current_setting('ivisit.retirement_disposable_fixture'"));assert(!/^COMMIT;$/m.test(out));
const file=docs+'HOSPITAL_CD_JOINT_NARROW_CANDIDATE.sql';
if(process.argv.includes('--check'))assert.equal(read(file),out);else fs.writeFileSync(file,out);
console.log('Joint candidate generated; no remote connection.');
