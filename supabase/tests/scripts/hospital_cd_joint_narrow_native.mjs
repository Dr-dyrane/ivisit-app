/**
 * Native PG fixture for retirement SQL DRAFT. Not Supabase parity.
 * Usage from this repo: set RETIREMENT_PG_TOOL_DIR to private directory containing
 * embedded-postgres@17.9.0-beta.17 and pg; RETIREMENT_PG_DB_DIR to NEW cluster dir;
 * run node this-file. Local loopback only. No live connection string accepted.
 */
import { createRequire } from 'node:module';
import { readFileSync, existsSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import assert from 'node:assert/strict';import crypto from 'node:crypto';
const tool=process.env.RETIREMENT_PG_TOOL_DIR;
const dbdir=process.env.RETIREMENT_PG_DB_DIR;
if(!tool||!dbdir||existsSync(dbdir)) throw Error('Require private tool directory and NEW disposable cluster directory');
const req=createRequire(resolve(tool,'package.json'));
const {default:EmbeddedPostgres}=await import(req.resolve('embedded-postgres').replace(/\\/g,'/').replace(/^([A-Z]):/,'file:///$1:'));
const {Client}=req('pg');
const port=55498;
const pg=new EmbeddedPostgres({databaseDir:dbdir,user:'postgres',password:'fixture-local-only',port,persistent:true,postgresFlags:['-h','127.0.0.1'],initdbFlags:['--encoding=UTF8'],onLog:()=>{}});
const newClient=()=>new Client({host:'127.0.0.1',port,user:'postgres',password:'fixture-local-only',database:'postgres'});
const prefix='supabase/migrations/';
const files=['20260219000100_identity.sql','20260219000200_org_structure.sql','20260219000300_logistics.sql','20260219000400_finance.sql','20260219000600_analytics.sql','20260219000500_ops_content.sql','20260219000800_emergency_logic.sql'];
const canonical=files.map(f=>readFileSync(prefix+f,'utf8'));
const tables=['profiles','organizations','hospitals','organization_facility_claims','organization_verification_documents','doctors','doctor_schedules','emergency_doctor_assignments','ambulances','emergency_requests','emergency_responder_assignments','ambulance_staff_assignments','visits','patient_wallets','payments','insurance_policies','insurance_billing','admin_audit_log','notifications','wallet_ledger','organization_wallets','emergency_chat_rooms','emergency_status_transitions','providers','hospital_media','service_pricing','room_pricing'];
const extract=(name)=>{
 const s=canonical.find(s=>s.includes('CREATE TABLE IF NOT EXISTS public.'+name+' ('));
 assert(s,name);
 const m=s.match(new RegExp('CREATE TABLE IF NOT EXISTS public\\.'+name+' \\([\\s\\S]*?\\r?\\n\\);'));
 assert(m,name);
 return m[0].replace(/GEOMETRY\s*\([^)]*\)/gi,'text');
};
let c,d;
try{
 await pg.initialise();await pg.start();
 c=newClient();await c.connect();
 console.log('ENGINE', (await c.query('select version() as engine')).rows[0].engine);
 // Explicit, isolated auth schema and trigger shim; actual table DDL extracted
 // from checked-in migration definitions, GEOMETRY columns replaced with text.
 await c.query(`
 CREATE ROLE anon;CREATE ROLE authenticated;CREATE ROLE service_role;
 CREATE SCHEMA auth;
 CREATE TABLE auth.users(id uuid PRIMARY KEY,instance_id uuid,aud text,role text,email text,
 email_confirmed_at timestamptz,raw_app_meta_data jsonb,raw_user_meta_data jsonb,
 created_at timestamptz,updated_at timestamptz,confirmation_token text,recovery_token text,
 email_change_token_new text,is_sso_user boolean);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
 SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
 GRANT USAGE ON SCHEMA auth TO authenticated,anon,service_role;
 `);
 for(const name of tables) await c.query(extract(name));
 await c.query(`
 CREATE FUNCTION auth.fixture_profile() RETURNS trigger LANGUAGE plpgsql AS $$
 BEGIN INSERT INTO public.profiles(id,email) VALUES(NEW.id,NEW.email); RETURN NEW; END $$;
 CREATE TRIGGER fixture_profile AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION auth.fixture_profile();
 -- Mirror read-only Hospital and admin audit policy boundary for role test.
 ALTER TABLE public.hospitals ENABLE ROW LEVEL SECURITY;
 ALTER TABLE public.admin_audit_log ENABLE ROW LEVEL SECURITY;
 GRANT SELECT ON public.hospitals,public.admin_audit_log TO authenticated;
 CREATE POLICY fixture_hospital_read ON public.hospitals FOR SELECT TO authenticated USING(true);
 CREATE POLICY fixture_audit_read ON public.admin_audit_log FOR SELECT TO authenticated
  USING(EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND p.role='admin'));
 GRANT SELECT ON public.profiles TO authenticated;
 -- Intentionally broad scratch grants, ensure release review revokes them.
 GRANT DELETE,TRUNCATE ON public.hospitals TO anon,authenticated;
 GRANT TRUNCATE ON public.hospitals TO service_role;
 GRANT TRUNCATE ON public.admin_audit_log TO anon,authenticated,service_role;
 SET ivisit.retirement_disposable_fixture='yes';
 `);

 const security=readFileSync(prefix+'20260219000700_security.sql','utf8').replace(/\r/g,'');
 const fstart=security.indexOf('CREATE OR REPLACE FUNCTION public.p_is_admin('), fend=security.indexOf('$$',security.indexOf('$$',fstart)+2);
 await c.query(security.slice(fstart,security.indexOf(';',fend)+1));
 await c.query('drop policy fixture_audit_read on public.admin_audit_log');
 const start=security.indexOf('CREATE POLICY "Admins read audit log"');
 await c.query(security.slice(start,security.indexOf(';',start)+1));
 // Exact original canonical destructive definition (never execute it in
 // known fixture). The proposed old receiver replacement must deny it.
 const core=readFileSync(prefix+'20260219010000_core_rpcs.sql','utf8').replace(/\r/g,'');
 const f=core.indexOf('CREATE OR REPLACE FUNCTION public.delete_hospital_by_admin(');
 const suffix='$$ LANGUAGE plpgsql SECURITY DEFINER;';
 const end=core.indexOf(suffix,f);
 assert(f>=0&&end>f);
 await c.query(core.slice(f,end+suffix.length));
 await c.query('grant execute on function public.delete_hospital_by_admin(uuid) to anon,authenticated,service_role');
 const orgDDL=canonical[1].replace(/\r/g,'');
 const taxonomyStart=orgDDL.indexOf('ALTER TABLE public.hospitals\n  ADD COLUMN IF NOT EXISTS provider_type');
 const taxonomyEnd=orgDDL.indexOf(';',taxonomyStart);
 await c.query(orgDDL.slice(taxonomyStart,taxonomyEnd+1));
 const normalizeStart=orgDDL.indexOf('CREATE OR REPLACE FUNCTION public.normalize_hospital_bed_state()');
 const normalizeEnd=orgDDL.indexOf(';',orgDDL.indexOf('$$ LANGUAGE plpgsql',normalizeStart));
 await c.query(orgDDL.slice(normalizeStart,normalizeEnd+1));
 const normalizeTrigger=orgDDL.indexOf('CREATE TRIGGER normalize_hosp_bed_state');
 await c.query(orgDDL.slice(normalizeTrigger,orgDDL.indexOf(';',normalizeTrigger)+1));
 const syncStart=orgDDL.indexOf('CREATE OR REPLACE FUNCTION public.sync_dispatch_eligibility()');
 const syncEnd=orgDDL.indexOf(';',orgDDL.indexOf('$$ LANGUAGE plpgsql',syncStart));
 await c.query(orgDDL.slice(syncStart,syncEnd+1));
 const trgStart=orgDDL.indexOf('CREATE TRIGGER trg_sync_dispatch_eligibility');
 await c.query(orgDDL.slice(trgStart,orgDDL.indexOf(';',trgStart)+1));
 // Exact live claim definition and canonical document-review receiver.
 await c.query(JSON.parse(readFileSync(process.env.RETIREMENT_PG_CLAIM_DONOR||'supabase/docs/HOSPITAL_CREATE_LIVE_CATALOG_CLAIM.json','utf8')).definition);
 const reviewStart=core.indexOf('CREATE OR REPLACE FUNCTION public.review_organization_verification_document(');
 const reviewMarker=core.slice(reviewStart).match(/AS\s+(\$function\$|\$\$)/i);
 const reviewEnd=core.indexOf(reviewMarker[1],reviewStart+reviewMarker.index+reviewMarker[0].length);
 await c.query(core.slice(reviewStart,core.indexOf(';',reviewEnd+reviewMarker[1].length)+1));
 await c.query(`
 CREATE SCHEMA storage;
 CREATE TABLE storage.objects(bucket_id text,name text,metadata jsonb,PRIMARY KEY(bucket_id,name));
 CREATE FUNCTION storage.extension(text) RETURNS text LANGUAGE SQL IMMUTABLE AS $$ SELECT regexp_replace($1,'^.*\\.','') $$;
 CREATE FUNCTION public.ST_MakePoint(double precision,double precision) RETURNS point LANGUAGE SQL IMMUTABLE AS $$ SELECT point($1,$2) $$;
 CREATE FUNCTION public.ST_SetSRID(point,integer) RETURNS point LANGUAGE SQL IMMUTABLE AS $$ SELECT $1 $$;`);
 console.log('Exact joint donor catalog hashes', (await c.query("SELECT md5(pg_get_functiondef('public.review_console_facility_claim(uuid,text,text)'::regprocedure)) claim_hash, md5(pg_get_functiondef('public.delete_hospital_by_admin(uuid)'::regprocedure)) delete_hash")).rows[0]);
 const canonicalRuntime=process.argv.includes('--canonical');
 if(canonicalRuntime){
   const pillar=readFileSync('supabase/migrations/20260219010000_core_rpcs.sql','utf8');
   const start=pillar.indexOf('-- BEGIN HOSPITAL C/D LIFECYCLE CONTRACT (2026-12-26)');
   const endMarker='-- END HOSPITAL C/D LIFECYCLE CONTRACT (2026-12-26)';
   const end=pillar.indexOf(endMarker,start);
   assert(start>=0&&end>start);
   // Scope this replay to the complete C/D contract, avoiding unrelated later
   // pillars/overlays that require additional Supabase extensions and fixtures.
   const suffix=pillar.slice(start,process.argv.includes('--retirement-only')?end+endMarker.length:undefined);
   assert(!suffix.includes('HOSPITAL_JOINT_CATALOG_CHANGED'));
   await c.query(suffix);
 }else await c.query(readFileSync('supabase/docs/hospital-cd-release/20261226061000_hospital_cd_guarded_phase1.sql','utf8'));
 if(process.env.RETIREMENT_PG_CATALOG_OUT){
  const report={};
  const queries={
   functions: "select p.oid::regprocedure::text signature, pg_get_functiondef(p.oid) definition, pg_get_userbyid(p.proowner) owner, p.proacl::text acl from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.prokind='f' order by 1",
   triggers:"select t.tgrelid::regclass::text relation,t.tgname name,t.tgenabled enabled,pg_get_triggerdef(t.oid) definition from pg_trigger t join pg_class r on r.oid=t.tgrelid join pg_namespace n on n.oid=r.relnamespace where n.nspname='public' and not t.tgisinternal order by 1,2",
   policies:"select * from pg_policies where schemaname='public' order by tablename,policyname",
   relations:"select c.relname name,c.relkind kind,pg_get_userbyid(c.relowner) owner,c.relacl::text acl,c.relrowsecurity,c.relforcerowsecurity from pg_class c join pg_namespace n on c.relnamespace=n.oid where n.nspname='public' order by 1,2",
   attributes:"select a.attrelid::regclass::text relation,a.attname name,format_type(a.atttypid,a.atttypmod) type,a.attnotnull required,a.attacl::text acl,pg_get_expr(d.adbin,d.adrelid) default_value from pg_attribute a join pg_class c on c.oid=a.attrelid join pg_namespace n on n.oid=c.relnamespace left join pg_attrdef d on d.adrelid=a.attrelid and d.adnum=a.attnum where n.nspname='public' and a.attnum>0 and not a.attisdropped order by 1,2",
   constraints:"select c.conrelid::regclass::text relation,c.conname name,pg_get_constraintdef(c.oid) definition,c.convalidated validated from pg_constraint c join pg_namespace n on n.oid=c.connamespace where n.nspname='public' order by 1,2",
   indexes:"select schemaname,tablename,indexname,indexdef from pg_indexes where schemaname='public' order by tablename,indexname"
  };
  for(const [key,sql] of Object.entries(queries))report[key]=(await c.query(sql)).rows;
  writeFileSync(process.env.RETIREMENT_PG_CATALOG_OUT,JSON.stringify(report,null,2));
  console.log('CATALOG SNAPSHOT',Object.fromEntries(Object.entries(report).map(([key,rows])=>[key,rows.length])));
 }
 for(const r of ['anon','authenticated','service_role']){
  const grants=(await c.query("select has_function_privilege($1,'public.delete_hospital_by_admin(uuid)','EXECUTE') legacy,has_table_privilege($1,'public.admin_audit_log','TRUNCATE') truncate_audit,has_table_privilege($1,'public.hospitals','TRUNCATE') truncate_hospital",[r])).rows[0];
  assert.deepEqual(grants,{legacy:false,truncate_audit:false,truncate_hospital:false});
 }
 for(const r of ['anon','authenticated'])assert.equal((await c.query("select has_table_privilege($1,'public.hospitals','DELETE') allowed",[r])).rows[0].allowed,false);

 const ids=(await c.query("select gen_random_uuid() owner,gen_random_uuid() reviewer,gen_random_uuid() other,gen_random_uuid() patient,gen_random_uuid() org,gen_random_uuid() org2,gen_random_uuid() hospital,gen_random_uuid() token,gen_random_uuid() token2,gen_random_uuid() token3")).rows[0];
 const {owner,reviewer,other,patient,org,org2,hospital,token,token2,token3}=ids;
 for (const id of [owner,reviewer,other,patient])await c.query("insert into auth.users(id,email) values($1,$2)",[id,id+'@example.invalid']);
 await c.query("insert into public.organizations(id,name,verification_status) values($1,'Test org','verified'),($2,'Other','verified')",[org,org2]);
 await c.query("update public.profiles set role='org_admin',onboarding_status='complete',organization_id=$2 where id=$1",[owner,org]);
 await c.query("update public.profiles set role='org_admin',onboarding_status='complete',organization_id=$2 where id=$1",[other,org2]);
 await c.query("update public.profiles set role='admin' where id=$1",[reviewer]);
 await c.query("insert into public.hospitals(id,name,address,organization_id,verified) values($1,'Test hospital','Test address',$2,true)",[hospital,org]);
 const role=async(client,actor)=>{await client.query('reset role');await client.query('set role authenticated');await client.query("select set_config('request.jwt.claim.sub',$1,false)",[actor]);};
 const request=(client,id=token)=>client.query("select public.request_hospital_retirement_review($1,$2,$3,'reason private') result",[hospital,org,id]);
 const list=client=>client.query('select * from public.list_hospital_retirement_reviews()');
 const resolveReview=(client,id,decision)=>client.query("select public.resolve_hospital_retirement_review($1,$2,$3,'resolution') result",[hospital,id,decision]);
 await role(c,owner); assert.equal((await request(c)).rows[0].result.state,'pending');
 await role(c,reviewer);
 if(!canonicalRuntime){
 assert.equal((await list(c)).rows[0].approval_available,false);
 await assert.rejects(c.query("select public.approve_hospital_retirement_review($1,$2,'approved') result",[hospital,token]),e=>e.code==='42501');
 await c.query('reset role');
 await c.query(readFileSync('supabase/docs/hospital-cd-release/20261226062000_hospital_cd_enable_final_approval.sql','utf8'));
 }
 await role(c,reviewer);
 assert.equal((await list(c)).rows[0].approval_available,true);
 console.log(canonicalRuntime?'PASS consolidated canonical runtime: platform queue available':'PASS phase1 server denies final approval/queue false; separately enabled phase2 queue true');
 await c.query('reset role');
 // Private proof path only; owner executes with explicit JWT identity.
 const approve=client=>client.query("select public.approve_hospital_retirement_review($1,$2,'approved') result",[hospital,token]);
 await c.query("select set_config('request.jwt.claim.sub',$1,false)",[reviewer]);
 d=newClient();await d.connect();
 await d.query('begin');await d.query("insert into public.visits(hospital_id,status) values($1,'completed')",[hospital]);
 await assert.rejects(approve(c),e=>e.code==='55P03');
 await d.query('commit');
 const blocked=(await approve(c)).rows[0].result;assert.equal(blocked.state,'blocked');assert.equal(blocked.blockers.visits,1);
 // Scratch cleanup allows independent positive fixture, never clinical deletion in receiver.
 await c.query('delete from public.visits where hospital_id=$1',[hospital]);
 await c.query("insert into public.payments(organization_id,amount,status) values($1,1,'completed')",[org]);
 assert.equal((await approve(c)).rows[0].result.blockers.ambiguous_org_payment,1);
 await c.query('delete from public.payments where organization_id=$1',[org]);
 const pay=(await c.query("insert into public.payments(amount,status,metadata) values(1,'completed',jsonb_build_object('hospital_id',$1::text)) returning id",[hospital])).rows[0].id;
 const linked=(await c.query("insert into public.wallet_ledger(wallet_id,amount,transaction_type,reference_id) values(gen_random_uuid(),1,'credit',$1) returning id",[pay])).rows[0].id;
 const indirect=(await approve(c)).rows[0].result; assert.equal(indirect.blockers.indirect_payment,1);assert.equal(indirect.blockers.indirect_ledger,1);
 await c.query("delete from public.wallet_ledger where id=$1",[linked]);await c.query("delete from public.payments where id=$1",[pay]);
 const alias=(await c.query("insert into public.hospitals(name,address) values('TEST   HOSPITAL','Test address') returning id")).rows[0].id;
 assert.equal((await approve(c)).rows[0].result.blockers.duplicate_identity,1);
 await c.query("delete from public.hospitals where id=$1",[alias]);
 await c.query("update public.hospitals set place_id='ChI_fixture_retired' where id=$1",[hospital]);
 await role(c,owner);await assert.rejects(c.query("select public.approve_hospital_retirement_review($1,$2,'approved') result",[hospital,token]),e=>e.code==='42501');
 await c.query('reset role');await c.query("select set_config('request.jwt.claim.sub',$1,false)",[reviewer]);
 await role(c,reviewer);const retired=(await approve(c)).rows[0].result;assert.equal(retired.state,'retired');
 assert.equal((await approve(c)).rows[0].result.idempotent,true);
 await c.query('reset role');const h=(await c.query('select * from public.hospitals where id=$1',[hospital])).rows[0];
 assert.deepEqual(h.bed_availability,{available:0,icu:0,standard:0,total:0});assert.equal(h.status,'offline');assert(h.retired_at);assert.equal(h.verified,true);assert.equal(h.dispatch_eligible,false);assert.equal(h.booking_eligible,false);assert.equal(h.emergency_eligible,false);
 await c.query('alter role service_role bypassrls; grant select,insert,update,delete on public.hospitals,public.visits,public.payments,public.wallet_ledger to service_role;set role service_role');
 await assert.rejects(c.query("insert into public.visits(hospital_id,status) values($1,'upcoming')",[hospital]),/Retired facility/);
 await assert.rejects(c.query("update public.hospitals set status='available' where id=$1",[hospital]),/Retired facility/);
 await assert.rejects(c.query("delete from public.hospitals where id=$1",[hospital]),/Retired facility/);
 await assert.rejects(c.query("insert into public.payments(amount,metadata) values(1,jsonb_build_object('facility_id',$1::text))",[hospital]),/Retired facility/);
 await assert.rejects(c.query("insert into public.wallet_ledger(wallet_id,amount,transaction_type,metadata) values(gen_random_uuid(),1,'credit',jsonb_build_object('hospital_id',$1::text))",[hospital]),/Retired facility/);
 await assert.rejects(c.query("insert into public.hospitals(name,address,place_id) values('test  hospital','TEST ADDRESS','ChI_alias')"),/Retired facility identity/);
 await assert.rejects(c.query("select public.approve_hospital_retirement_review($1,$2,'approved') result",[hospital,token]),e=>e.code==='42501');
 const discovery=(await c.query("select public.retired_provider_discovery_ordinals($1::jsonb) result",[JSON.stringify([{id:hospital},{place_id:'ChI_fixture_retired'},{name:'TEST HOSPITAL',address:' Test  address '},{place_id:'unrelated'}])])).rows[0].result;
 assert.deepEqual(discovery,[1,2,3]);
 await c.query('reset role');
 await role(c,owner);
 await assert.rejects(c.query("select public.retired_provider_discovery_ordinals('[]'::jsonb)"),e=>e.code==='42501');
 assert.equal((await list(c)).rowCount,0);assert.equal((await request(c)).rows[0].result.state,'retired');
 // Joint Create/Retire interop: actual candidate RPCs and private metadata authority.
 await c.query('reset role');
 const marker=crypto.randomUUID();
 const path='onboarding/'+owner+'/'+marker+'.pdf';
 await c.query("insert into storage.objects values('documents',$1,'{\"mimetype\":\"application/pdf\",\"size\":30}')",[path]);
 const doc=JSON.stringify([{storagePath:path,originalName:'synthetic.pdf',documentType:'registration'}]);
 await role(c,owner);
 const created=(await c.query("select public.request_additional_hospital($1,NULL,$2,'Synthetic facility road',6.1234,3.1234,$3::jsonb) result",[org,'Joint facility '+marker,doc])).rows[0].result;
 assert.equal(created.outcome,'verification_pending');
 const cid=created.facilityId;
 assert.equal((await c.query("select action from public.search_additional_hospital_candidates($1,$2)",[org,marker])).rows[0].action,'existing');
 await c.query('reset role');
 const createdRecord=(await c.query('select * from public.hospitals where id=$1',[cid])).rows[0];
 assert.equal(createdRecord.management_activation_pending,true);assert.equal(createdRecord.status,'offline');
 assert.equal(createdRecord.dispatch_eligible,false);assert.equal(createdRecord.booking_eligible,false);
 await role(c,other);
 await assert.rejects(c.query("select public.request_additional_hospital($1,$2,NULL,NULL,NULL,NULL,'[]')",[org2,cid]),/FACILITY_UNAVAILABLE/);
 await role(c,owner);
 const ct=crypto.randomUUID();
 assert.equal((await c.query("select public.request_hospital_retirement_review($1,$2,$3,'unused synthetic facility') result",[cid,org,ct])).rows[0].result.state,'pending');
 assert.equal((await list(c)).rows.find(x=>x.request_id===ct).approval_available,false);
 await role(c,reviewer);
 assert.equal((await list(c)).rows.find(x=>x.request_id===ct).approval_available,true);
 const done=(await c.query("select public.approve_hospital_retirement_review($1,$2,'reviewed synthetic') result",[cid,ct])).rows[0].result;
 assert.deepEqual(done,{state:'retired',request_id:ct});
 assert.equal((await c.query("select public.approve_hospital_retirement_review($1,$2,'reviewed synthetic') result",[cid,ct])).rows[0].result.idempotent,true);
 await role(c,owner);
 assert.equal((await c.query("select action from public.search_additional_hospital_candidates($1,$2)",[org,marker])).rows[0].action,'unavailable');
 await assert.rejects(c.query("select public.request_additional_hospital($1,$2,NULL,NULL,NULL,NULL,'[]')",[org,cid]),/FACILITY_RETIRED/);
 assert.equal((await c.query("select public.request_hospital_retirement_review($1,$2,$3,'unused synthetic facility') result",[cid,org,ct])).rows[0].result.state,'retired');
 await assert.rejects(c.query("select public.request_hospital_retirement_review($1,$2,$3,'new token')",[cid,org,crypto.randomUUID()]),/Already retired/);
 await c.query('reset role');
 const retained=(await c.query("select count(*)::int n from public.organization_verification_documents where facility_id=$1",[cid])).rows[0].n;
 assert.equal(retained,1);
 console.log('PASS shared Create->Retire: own/foreign authority, pending offline, typed queue, idempotent retired token, retained private evidence, retired identity unavailable/non-resurrectable');
 console.log('PASS final review-only indirect/discovery kernel: concurrent committed visit, ambiguous payment, role, approval, marker, retry, service direct writer/reopen/delete, queue removal');
 console.log('LIMIT: exact live catalog and actual deployed Edge parity not verified; synthetic isolated fixture only.');
}finally{if(d)await d.end().catch(()=>{});if(c)await c.end().catch(()=>{});await pg.stop().catch(()=>{});}
