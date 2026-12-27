/* Real PostgreSQL 17 loopback; no live connection accepted. Relevant canonical
 * DDL and actual command/readiness/offer/staff/notification bodies, explicit
 * auth and geometry shims. Disposable DB only. */
import {createRequire} from 'node:module';import {readFileSync,existsSync} from 'node:fs';
import {resolve} from 'node:path';import assert from 'node:assert/strict';import {randomUUID} from 'node:crypto';
const tool=process.env.RETIREMENT_PG_TOOL_DIR, dbdir=process.env.RETIREMENT_PG_DB_DIR;
if(!tool||!dbdir||existsSync(dbdir))throw Error('Private tooling and NEW disposable cluster required');
const req=createRequire(resolve(tool,'package.json'));const {default:EP}=await import(req.resolve('embedded-postgres').replace(/\\/g,'/').replace(/^([A-Z]):/,'file:///$1:'));const {Client}=req('pg');
const port=55509,server=new EP({databaseDir:dbdir,user:'postgres',password:'local-fixture-only',port,persistent:true,postgresFlags:['-h','127.0.0.1'],initdbFlags:['--encoding=UTF8'],onLog:()=>{}});
const client=()=>new Client({host:'127.0.0.1',port,user:'postgres',password:'local-fixture-only',database:'postgres'});
const read=p=>readFileSync(p,'utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const files=['000000','000100','000200','000300','000400','000500','000600','000700','000800','000900','010000'];
const names=['infra','identity','org_structure','logistics','finance','ops_content','analytics','security','emergency_logic','automations','core_rpcs'];
const scripts=files.map((s,i)=>read('supabase/migrations/20260219'+s+'_'+names[i]+'.sql'));
const extractTable=n=>{const s=scripts.find(x=>x.includes('CREATE TABLE IF NOT EXISTS public.'+n+' ('));assert(s,n);const m=s.match(new RegExp('CREATE TABLE IF NOT EXISTS public\\.'+n+' \\([\\s\\S]*?\\n\\);'));assert(m,n);return m[0].replace(/GEOMETRY\s*\([^)]*\)/gi,'text')};
const extractFunction=(s,n)=>{const st=s.indexOf('CREATE OR REPLACE FUNCTION public.'+n+'(');assert(st>=0,n);const d=s.indexOf('$$',st),e=s.indexOf('$$',d+2),f=s.indexOf(';',e);assert(d>st&&e>d&&f>e,n);return s.slice(st,f+1)};
const candidate=read('supabase/docs/ambulance-retirement/AMBULANCE_RETIREMENT_RELEASE_CANDIDATE.sql');
let c,d;
try {
 await server.initialise();await server.start();c=client();await c.connect();d=client();await d.connect();
 console.log('ENGINE',(await c.query('select version() engine')).rows[0].engine);
 await c.query(`
 CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS;
 CREATE SCHEMA auth; CREATE TABLE auth.users(id uuid primary key,email text);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
 GRANT USAGE ON SCHEMA auth TO anon,authenticated,service_role;
 CREATE DOMAIN geometry AS text; CREATE DOMAIN geography AS text;
 CREATE FUNCTION ST_MakePoint(float8,float8) RETURNS geometry LANGUAGE sql IMMUTABLE AS $$select ($1::text||','||$2::text)::geometry$$;
 CREATE FUNCTION ST_SetSRID(geometry,integer) RETURNS geometry LANGUAGE sql IMMUTABLE AS $$select $1$$;
 CREATE FUNCTION ST_X(geometry) RETURNS float8 LANGUAGE sql IMMUTABLE AS $$select split_part($1::text,',',1)::float8$$;
 CREATE FUNCTION ST_Y(geometry) RETURNS float8 LANGUAGE sql IMMUTABLE AS $$select split_part($1::text,',',2)::float8$$;
 CREATE FUNCTION ST_Distance(geography,geography) RETURNS float8 LANGUAGE sql IMMUTABLE AS $$select 0::float8$$;
 CREATE FUNCTION ST_DWithin(geography,geography,float8) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$select true$$;
 `);
 for(const t of ['profiles','organizations','hospitals','doctors','ambulances','emergency_requests','emergency_responder_assignments','ambulance_staff_assignments','emergency_status_transitions','admin_audit_log','notifications','payments','wallet_ledger']) await c.query(extractTable(t));
 const org=scripts[2];const start=org.indexOf('ALTER TABLE public.hospitals\n  ADD COLUMN IF NOT EXISTS provider_type');assert(start>=0);await c.query(org.slice(start,org.indexOf(';',start)+1));
 // Field additions and actual production trigger/unique-index bodies.
 await c.query('ALTER TABLE public.emergency_requests ADD COLUMN IF NOT EXISTS current_responder_assignment_id uuid');
 await c.query(extractFunction(scripts[0],'handle_updated_at'));
 await c.query(extractFunction(scripts[3],'protect_emergency_responder_assignment_history'));
 await c.query(`
 CREATE TRIGGER handle_ambulance_updated_at BEFORE UPDATE ON public.ambulances FOR EACH ROW EXECUTE FUNCTION public.handle_updated_at();
 CREATE TRIGGER handle_staff_updated_at BEFORE UPDATE ON public.ambulance_staff_assignments FOR EACH ROW EXECUTE FUNCTION public.handle_updated_at();
 CREATE TRIGGER trg_protect_emergency_responder_assignment_history BEFORE UPDATE OR DELETE ON public.emergency_responder_assignments FOR EACH ROW EXECUTE FUNCTION public.protect_emergency_responder_assignment_history();
 CREATE UNIQUE INDEX notifications_recipient_event_key_uidx ON public.notifications(user_id,event_key) WHERE event_key IS NOT NULL;
 CREATE UNIQUE INDEX idx_ambulance_staff_one_active_unit ON public.ambulance_staff_assignments(ambulance_id) WHERE status='active';
 CREATE UNIQUE INDEX idx_ambulance_staff_one_active_responder ON public.ambulance_staff_assignments(responder_id) WHERE status='active';
 CREATE UNIQUE INDEX idx_emergency_responder_assignment_active_request ON public.emergency_responder_assignments(emergency_request_id) WHERE status IN ('offered','accepted','arrived');
 CREATE UNIQUE INDEX idx_emergency_responder_assignment_active_ambulance ON public.emergency_responder_assignments(ambulance_id) WHERE status IN ('offered','accepted','arrived');
 CREATE UNIQUE INDEX idx_emergency_responder_assignment_active_responder ON public.emergency_responder_assignments(responder_id) WHERE status IN ('offered','accepted','arrived');
 ALTER TABLE public.ambulances ENABLE ROW LEVEL SECURITY;
 CREATE POLICY fixture_ambulance_read ON public.ambulances FOR SELECT TO authenticated USING (true);
 GRANT SELECT ON public.ambulances,public.profiles,public.organizations TO authenticated;
 GRANT DELETE,TRUNCATE ON public.ambulances TO anon,authenticated,service_role;
 GRANT UPDATE(call_sign,updated_at) ON public.ambulances TO authenticated;
 GRANT ALL ON public.ambulances,public.emergency_requests,public.emergency_responder_assignments,public.ambulance_staff_assignments,public.profiles,public.admin_audit_log TO service_role;
 GRANT TRUNCATE ON public.admin_audit_log TO anon,authenticated,service_role;
 `);
 await c.query(extractFunction(scripts[5],'emit_canonical_notification'));
 await c.query(extractFunction(scripts[8],'emergency_dispatch_payment_snapshot'));
 for(const n of ['canonicalize_emergency_status','get_eligible_ambulance_responders'])await c.query(extractFunction(scripts[10],n));
 const role=async(x,actor,dbrole='authenticated')=>{await x.query('reset role');await x.query("select set_config('request.jwt.claim.sub',$1,false),set_config('request.jwt.claims',$2,false)",[actor??'',JSON.stringify({sub:actor,role:dbrole})]);await x.query('set role '+dbrole)};
 const actor=async(x,role,org=null,type=null)=>{let id=randomUUID();await x.query('insert into auth.users values($1,$2)',[id,id+'@example.invalid']);await x.query("insert into public.profiles(id,role,organization_id,provider_type,onboarding_status) values($1,$2,$3,$4,'complete')",[id,role,org,type]);return id};
 const seed=async(x)=>{let org=randomUUID(),other=randomUUID(),hospital=randomUUID(),hospital2=randomUUID();await x.query("insert into public.organizations(id,name,verification_status,organization_type) values($1,'Fixture A','verified','hospital'),($2,'Fixture B','verified','hospital')",[org,other]);await x.query("insert into public.hospitals(id,name,address,organization_id,dispatch_eligible) values($1,'Fixture Hospital','Test',$2,true),($3,'Fixture B','Test',$4,true)",[hospital,org,hospital2,other]);const own=await actor(x,'org_admin',org),cross=await actor(x,'org_admin',other),admin=await actor(x,'admin'),dispatcher=await actor(x,'dispatcher',org),patient=await actor(x,'patient'),driver=await actor(x,'provider',org,'driver'),foreign=await actor(x,'provider',other,'driver'),driver2=await actor(x,'provider',org,'driver');return {org,other,hospital,hospital2,own,cross,admin,dispatcher,patient,driver,foreign,driver2}};
 const unit=async(x,s,opts={})=>{let id=randomUUID();await x.query("insert into public.ambulances(id,hospital_id,organization_id,profile_id,display_id,call_sign,type,status,location,location_received_at,telemetry_lease_expires_at) values($1,$2,$3,$4,$5,'Test unit','basic',$6,'1,1',now(),now()+interval '1 hour')",[id,opts.hospital===undefined?s.hospital:opts.hospital,opts.org===undefined?s.org:opts.org,opts.driver??null,'AMB-'+id.slice(0,8),opts.status??'available']);return id};
 const timestamp=async(x,id)=>(await x.query('select updated_at::text t from public.ambulances where id=$1',[id])).rows[0].t;
 const retire=(x,id,t)=>x.query('select public.retire_ambulance($1,$2::timestamptz) r',[id,t]);
 const expectFail=async(x,fn,code)=>{await x.query('savepoint neg');let error;try{await fn()}catch(e){error=e}await x.query('rollback to savepoint neg');await x.query('release savepoint neg');assert(error,'Expected failure');assert.equal(error.code,code,error.message)};
 const setupPaid=async(x,s,a=null,status='in_progress')=>{let id=randomUUID(),payment=randomUUID();await x.query("insert into public.emergency_requests(id,user_id,hospital_id,ambulance_id,status,service_type,payment_status,ambulance_type) values($1,$2,$3,$4,$5,'ambulance','paid','basic')",[id,s.patient,s.hospital,a,status]);await x.query("insert into public.payments(id,user_id,organization_id,emergency_request_id,amount,status,payment_method,metadata) values($1,$2,$3,$4,1,'completed','cash','{\"source\":\"approve_demo_cash_payment\",\"demo\":true,\"settlement\":\"simulated\"}')",[payment,s.patient,s.org,id]);await x.query('update public.emergency_requests set payment_id=$1 where id=$2',[payment,id]);return id};
 // Full relevant DDL + fixture inside rollback, exactly no permanent rows.
 await c.query('begin');await c.query(candidate);
 const s=await seed(c), a=await unit(c,s), t=await timestamp(c,a);
 assert.equal((await c.query("select has_function_privilege('authenticated','public.retire_ambulance(uuid,timestamptz)','EXECUTE') a,has_function_privilege('anon','public.retire_ambulance(uuid,timestamptz)','EXECUTE') b,has_function_privilege('service_role','public.retire_ambulance(uuid,timestamptz)','EXECUTE') c")).rows[0].a,true);
 for(const r of ['anon','authenticated','service_role'])assert.equal((await c.query("select has_table_privilege($1,'public.ambulances','TRUNCATE') x",[r])).rows[0].x,false);
 for(const [r,u] of [['anon',null],['authenticated',s.cross],['authenticated',s.dispatcher],['authenticated',s.patient],['authenticated',s.driver],['service_role',s.admin]]){await role(c,u,r);await expectFail(c,()=>retire(c,a,t),'42501')}
 await role(c,s.own);await expectFail(c,()=>retire(c,a,'2000-01-01T00:00:00Z'),'40001');
 await c.query('reset role');await c.query("update public.organizations set verification_status='pending' where id=$1",[s.org]);await role(c,s.own);await expectFail(c,()=>retire(c,a,t),'42501');await c.query('reset role');await c.query("update public.organizations set verification_status='verified' where id=$1",[s.org]);
 const conflict=await unit(c,s,{hospital:s.hospital2}), tc=await timestamp(c,conflict);await role(c,s.admin);await expectFail(c,()=>retire(c,conflict,tc),'42501');await c.query('reset role');
 const noOrg=await unit(c,s,{hospital:null,org:null}), tn=await timestamp(c,noOrg);await role(c,s.admin);await expectFail(c,()=>retire(c,noOrg,tn),'42501');await c.query('reset role');
 const badStaff=await unit(c,s,{driver:s.foreign}),tb=await timestamp(c,badStaff);await role(c,s.own);await expectFail(c,()=>retire(c,badStaff,tb),'42501');await c.query('reset role');
 const returning=await unit(c,s,{status:'returning'}),tr=await timestamp(c,returning);await role(c,s.own);await expectFail(c,()=>retire(c,returning,tr),'23514');await c.query('reset role');
 // Direct service marker and fake audit are independently denied.
 await role(c,s.admin,'service_role');await expectFail(c,()=>c.query("update public.ambulances set retired_at=now(),status='offline',profile_id=null,telemetry_lease_expires_at=null where id=$1",[a]),'42501');await expectFail(c,()=>c.query("insert into public.admin_audit_log(admin_id,action,details) values($1,'ambulance_retired','{}')",[s.admin]),'42501');await c.query('reset role');
 // Actual staffing receiver works normally before retirement.
 await role(c,s.own);const staffed=(await c.query('select public.staff_ambulance_responder($1,$2) r',[a,s.driver])).rows[0].r;assert(staffed.success);await c.query('reset role');
 await c.query('update public.profiles set assigned_ambulance_id=upper($1::text) where id=$2',[a,s.driver]);
 const history=await setupPaid(c,s,a,'completed');const asg=randomUUID();
 await c.query("insert into public.emergency_responder_assignments(id,emergency_request_id,ambulance_id,responder_id,organization_id,status) values($1,$2,$3,$4,$5,'completed')",[asg,history,a,s.driver,s.org]);
 const tt=await timestamp(c,a);await role(c,s.own);
 const rec=(await retire(c,a,tt)).rows[0].r;assert.equal(rec.already_retired,false);assert.equal(rec.released_staffing_count,1);assert.equal(rec.status,'offline');
 const replay=(await retire(c,a,tt)).rows[0].r;assert.equal(replay.already_retired,true);assert.equal(replay.retired_at,rec.retired_at);
 await expectFail(c,()=>c.query('select public.staff_ambulance_responder($1,$2)',[a,s.driver2]),'42501');await c.query('reset role');
 assert.equal((await c.query('select ambulance_id from public.emergency_requests where id=$1',[history])).rows[0].ambulance_id,a);
 assert.equal((await c.query('select status from public.emergency_responder_assignments where id=$1',[asg])).rows[0].status,'completed');
 assert.equal((await c.query('select status,end_reason from public.ambulance_staff_assignments where id=$1',[staffed.staffing_id])).rows[0].end_reason,'ambulance_retired');
 assert.equal((await c.query('select assigned_ambulance_id from public.profiles where id=$1',[s.driver])).rows[0].assigned_ambulance_id,null);
 assert.equal((await c.query("select count(*)::int n from public.admin_audit_log where action='ambulance_retired' and details->>'ambulance_id'=$1",[a])).rows[0].n,1);
 assert.equal((await c.query("select count(*)::int n from public.notifications where event_key=$1 and user_id=$2",['ambulance_retirement:'+a+':'+s.driver,s.driver])).rows[0].n,1);
 assert.equal((await c.query('select * from public.get_eligible_ambulance_responders($1) where responder_id=$2',[s.org,s.driver])).rows[0].linked_ambulance_id,null);
 const readback=(await c.query('select public.ambulance_dispatch_readiness_snapshot($1,null) r',[a])).rows[0].r;assert.equal(readback.ready,false);assert(readback.reasons.includes('ambulance_retired'));
 assert(!(await c.query('select * from public.nearby_ambulances(1,1,50)')).rows.some(r=>r.id===a));
 const request=await setupPaid(c,s);
 const deny=(await c.query("select public.offer_responder_assignment($1,$2,$3,'fixture') r",[request,a,s.admin])).rows[0].r;assert.equal(deny.code,'AMBULANCE_RETIRED');
 // Actual otherwise-eligible control still offers; no clinical/payment action outside scratch.
 const live=await unit(c,s);await role(c,s.own);await c.query('select public.staff_ambulance_responder($1,$2)',[live,s.driver]);await c.query('reset role');
 const offer=(await c.query("select public.offer_responder_assignment($1,$2,$3,'fixture') r",[request,live,s.admin])).rows[0].r;assert.equal(offer.success,true,JSON.stringify(offer));
 const tl=await timestamp(c,live);await role(c,s.own);await expectFail(c,()=>retire(c,live,tl),'23514');await c.query('reset role');
 // Unresolved request with no current_call and an offered assignment also block independently.
 const linked=await unit(c,s);await setupPaid(c,s,linked);const tk=await timestamp(c,linked);await role(c,s.own);await expectFail(c,()=>retire(c,linked,tk),'23514');await c.query('reset role');
 // Service cannot revive, detach retained history, attach new requests, assign cache, or remove receipt.
 await role(c,s.admin,'service_role');
 await expectFail(c,()=>c.query("update public.ambulances set status='available' where id=$1",[a]),'42501');
 await expectFail(c,()=>c.query('delete from public.ambulances where id=$1',[a]),'42501');
 await expectFail(c,()=>c.query('update public.emergency_requests set ambulance_id=null where id=$1',[history]),'42501');
 await expectFail(c,()=>c.query("update public.emergency_requests set ambulance_id=$1 where id=$2",[a,request]),'42501');
 await expectFail(c,()=>c.query('update public.profiles set assigned_ambulance_id=$1 where id=$2',[a,s.driver2]),'42501');
 await expectFail(c,()=>c.query("delete from public.admin_audit_log where action='ambulance_retired'"),'42501');
 await c.query('reset role');await c.query('rollback');
 assert.equal((await c.query("select to_regprocedure('public.retire_ambulance(uuid,timestamptz)') is null absent,(select count(*) from public.ambulances)=0 empty")).rows[0].absent,true);
 assert.equal((await c.query('select count(*)::int n from public.admin_audit_log')).rows[0].n,0);
 console.log('PASS exact rollback: scope/approval, stale, history, staffing, audit, notification, actual readiness/nearby/offer, direct bypass, zero residue');
 // Separate committed synthetic race ONLY in disposable native DB.
 await c.query(candidate);const ss=await seed(c),u=await unit(c,ss),ut=await timestamp(c,u);
 await d.query('begin');await d.query("insert into public.emergency_requests(hospital_id,ambulance_id,status,service_type) values($1,$2,'pending_approval','ambulance')",[ss.hospital,u]);
 await role(c,ss.own);await assert.rejects(retire(c,u,ut),e=>e.code==='55P03');await d.query('commit');await assert.rejects(retire(c,u,ut),e=>e.code==='23514');await c.query('reset role');
 const v=await unit(c,ss),vt=await timestamp(c,v);await c.query('begin');await role(c,ss.own);assert.equal((await retire(c,v,vt)).rows[0].r.success,true);
 const attach=d.query("insert into public.emergency_requests(hospital_id,ambulance_id,status,service_type) values($1,$2,'pending_approval','ambulance')",[ss.hospital,v]);
 const rejected=assert.rejects(attach,e=>e.code==='42501');await new Promise(r=>setTimeout(r,100));await c.query('commit');await rejected;await c.query('reset role');
 console.log('PASS actual concurrent reference first (55P03 then 23514), retirement first (new reference rejected 42501)');
 // Canonical offer writer and retirement share the unit row lock both orders.
 const w=await unit(c,ss);await role(c,ss.own);await c.query('select public.staff_ambulance_responder($1,$2)',[w,ss.driver]);await c.query('reset role');
 const wt=await timestamp(c,w), wr=await setupPaid(c,ss);
 await d.query('begin');assert.equal((await d.query("select public.offer_responder_assignment($1,$2,$3,'fixture') r",[wr,w,ss.admin])).rows[0].r.success,true);
 await role(c,ss.own);await assert.rejects(retire(c,w,wt),e=>e.code==='55P03');await d.query('commit');await assert.rejects(retire(c,w,wt),e=>e.code==='40001');const wf=await timestamp(c,w);await assert.rejects(retire(c,w,wf),e=>e.code==='23514');await c.query('reset role');
 const y=await unit(c,ss);await role(c,ss.own);await c.query('select public.staff_ambulance_responder($1,$2)',[y,ss.driver2]);await c.query('reset role');
 const yt=await timestamp(c,y), yr=await setupPaid(c,ss);await c.query('begin');await role(c,ss.own);await retire(c,y,yt);
 const offerAfter=d.query("select public.offer_responder_assignment($1,$2,$3,'fixture') r",[yr,y,ss.admin]);
 await new Promise(r=>setTimeout(r,100));await c.query('commit');assert.equal((await offerAfter).rows[0].r.code,'AMBULANCE_RETIRED');await c.query('reset role');
 // Staff-first row lock prevents retirement; retire-first cannot restaff.
 const z=await unit(c,ss),zt=await timestamp(c,z);await d.query('begin');await role(d,ss.own);await d.query('select public.staff_ambulance_responder($1,$2)',[z,ss.driver2]);
 await role(c,ss.own);await assert.rejects(retire(c,z,zt),e=>e.code==='55P03');await d.query('commit');await d.query('reset role');
 await assert.rejects(retire(c,z,zt),e=>e.code==='40001');await c.query('reset role');const fresh=await timestamp(c,z);await c.query('begin');await role(c,ss.own);await retire(c,z,fresh);
 await role(d,ss.own);const staffAfter=assert.rejects(d.query('select public.staff_ambulance_responder($1,$2)',[z,ss.driver2]),e=>e.code==='42501');
 await new Promise(r=>setTimeout(r,100));await c.query('commit');await staffAfter;await c.query('reset role');await d.query('reset role');
 console.log('PASS actual canonical offer and staffing concurrency: both orderings, stale version rejection, no reattach');
}finally{if(d)await d.end().catch(()=>{});if(c)await c.end().catch(()=>{});await server.stop().catch(()=>{})}
