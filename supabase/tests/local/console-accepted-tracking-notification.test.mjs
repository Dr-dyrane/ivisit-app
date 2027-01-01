import fs from 'node:fs';
import assert from 'node:assert/strict';
import {test} from 'node:test';
const {PGlite}=await import(process.env.IVISIT_PGLITE_MODULE||'@electric-sql/pglite');
const core=fs.readFileSync(new URL('../../migrations/20260219010000_core_rpcs.sql',import.meta.url),'utf8');
const ops=fs.readFileSync(new URL('../../migrations/20260219000500_ops_content.sql',import.meta.url),'utf8');
function extract(sql,name){const start=sql.indexOf('CREATE OR REPLACE FUNCTION public.'+name+'(');const end=sql.indexOf('$$ LANGUAGE',start);assert(start>=0&&end>=start);return sql.slice(start,sql.indexOf(';',end)+1);}
const id=n=>'10000000-0000-4000-8000-'+String(n).padStart(12,'0');
const [patient,driver,dispatchAdmin,dispatcher,hospitalAdmin,outsider,departed,pending,viewer,globalAdmin,org,hospitalOrg,otherOrg,facility,unit,request,assignment,dualAdmin]=Array.from({length:18},(_,i)=>id(i+1));
test('canonical accepted workflow notifies only active authorized operators and patient, once each',async()=>{
 const db=new PGlite();
 try{
 await db.exec(`
 CREATE SCHEMA auth;
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('fixture.actor',true),'')::uuid $$;
 CREATE TABLE profiles(id uuid PRIMARY KEY,role text,organization_id uuid,full_name text,phone text,staff_departed_at timestamptz,onboarding_status text);
 CREATE TABLE hospitals(id uuid PRIMARY KEY,organization_id uuid);
 CREATE TABLE ambulances(id uuid PRIMARY KEY,status text,current_call uuid,updated_at timestamptz,call_sign text,vehicle_number text,type text,license_plate text,location text,heading numeric,location_accuracy_meters numeric,location_observed_at timestamptz,location_received_at timestamptz,telemetry_sequence bigint,telemetry_lease_expires_at timestamptz);
 CREATE TABLE emergency_requests(id uuid PRIMARY KEY,user_id uuid,hospital_id uuid,current_responder_assignment_id uuid,status text,ambulance_id uuid,dispatch_organization_id uuid,responder_id uuid,responder_name text,responder_phone text,responder_vehicle_type text,responder_vehicle_plate text,responder_location text,responder_heading numeric,responder_location_accuracy_meters numeric,responder_location_observed_at timestamptz,responder_location_received_at timestamptz,responder_telemetry_sequence bigint,responder_telemetry_lease_expires_at timestamptz,updated_at timestamptz);
 CREATE TABLE emergency_responder_assignments(id uuid PRIMARY KEY,emergency_request_id uuid,responder_id uuid,ambulance_id uuid,organization_id uuid,status text,offer_expires_at timestamptz,accepted_at timestamptz,updated_at timestamptz);
 CREATE FUNCTION emergency_dispatch_payment_snapshot(uuid) RETURNS jsonb LANGUAGE sql AS $$ SELECT '{"ready":true}'::jsonb $$;
 CREATE FUNCTION ambulance_dispatch_readiness_snapshot(uuid,uuid) RETURNS jsonb LANGUAGE sql AS $$ SELECT '{"ready":true}'::jsonb $$;
 CREATE FUNCTION set_emergency_transition_context(p_source text,p_reason text,p_actor_id uuid,p_actor_role text,p_metadata jsonb,p_allow_status_write boolean) RETURNS void LANGUAGE sql AS $$ SELECT $$;
 CREATE FUNCTION release_current_responder_assignment(uuid,text,text,uuid,text) RETURNS jsonb LANGUAGE sql AS $$ SELECT '{}'::jsonb $$;
 INSERT INTO profiles(id,role,organization_id,staff_departed_at,onboarding_status) VALUES
 ('${patient}','patient',null,null,'complete'),('${driver}','provider','${org}',null,'complete'),
 ('${dispatchAdmin}','org_admin','${org}',null,'complete'),('${dispatcher}','dispatcher','${org}',null,'complete'),
 ('${hospitalAdmin}','org_admin','${hospitalOrg}',null,'complete'),('${outsider}','dispatcher','${otherOrg}',null,'complete'),
 ('${departed}','dispatcher','${org}',now(),'complete'),('${pending}','dispatcher','${org}',null,'pending'),
 ('${viewer}','viewer','${org}',null,'complete'),('${globalAdmin}','admin',null,null,'complete'),
 ('${dualAdmin}','admin','${org}',null,'complete');
 INSERT INTO hospitals VALUES('${facility}','${hospitalOrg}');
 INSERT INTO ambulances(id,status,current_call,call_sign) VALUES('${unit}','dispatched','${request}','Fixture');
 INSERT INTO emergency_requests(id,user_id,hospital_id,current_responder_assignment_id,status,ambulance_id,dispatch_organization_id) VALUES('${request}','${patient}','${facility}','${assignment}','in_progress','${unit}','${org}');
 INSERT INTO emergency_responder_assignments(id,emergency_request_id,responder_id,ambulance_id,organization_id,status,offer_expires_at) VALUES('${assignment}','${request}','${driver}','${unit}','${org}','offered',now()+interval '1 hour');
 `);
 await db.exec(ops.slice(ops.indexOf('CREATE TABLE IF NOT EXISTS public.notifications'),ops.indexOf('-- Internal callers')));
 await db.exec(extract(ops,'emit_canonical_notification'));
 await db.exec(extract(core,'responder_accept_emergency'));
 const setActor=actor=>db.query("select set_config('fixture.actor',$1,false)",[actor]);
 const call=async()=> (await db.query('select responder_accept_emergency($1) r',[request])).rows[0].r;
 await setActor(outsider);await assert.rejects(call,/Unauthorized/);
 assert.equal((await db.query('select count(*) n from notifications')).rows[0].n,0);
 await setActor(driver);assert.equal((await call()).success,true);
 const first=(await db.query('select user_id,event_key,action_type,target_id,title,metadata from notifications order by user_id')).rows;
 assert.deepEqual(first.map(r=>r.user_id),[patient,dispatchAdmin,dispatcher,hospitalAdmin,dualAdmin].sort());
 assert(first.every(r=>r.event_key===`emergency_request:${request}:assignment:${assignment}:accepted`&&r.target_id===request&&r.action_type==='track_emergency'));
 assert.equal(first.find(r=>r.user_id===patient).title,'Responder assigned');
 assert.equal(first.find(r=>r.user_id===dispatcher).title,'Ambulance on the way');
 assert.equal(first.find(r=>r.user_id===hospitalAdmin).metadata.recipientOrganizationId,hospitalOrg);
 assert.equal((await call()).already_accepted,true);
 assert.deepEqual((await db.query('select user_id,event_key,action_type,target_id,title,metadata from notifications order by user_id')).rows,first);
 assert.equal((await db.query('select status from emergency_requests where id=$1',[request])).rows[0].status,'accepted');
 }finally{await db.close();}
});
