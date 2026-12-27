/** Local disposable PostgreSQL/WASM fixture, no network or credentials.
 * Set IVISIT_PGLITE_PACKAGE to existing local @electric-sql/pglite package path.
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { randomUUID } = require('node:crypto');
const { PGlite } = require(process.env.IVISIT_PGLITE_PACKAGE || '@electric-sql/pglite');
const prefix = 'supabase/migrations/';
const core = fs.readFileSync(prefix+'20260219010000_core_rpcs.sql','utf8');
const automation = fs.readFileSync(prefix+'20260219000900_automations.sql','utf8');
const rpc = core.split('-- BEGIN CONSOLE_PROFILE_ADMIN_RPC')[1].split('-- END CONSOLE_PROFILE_ADMIN_RPC')[0];
const sync = automation.slice(automation.indexOf('CREATE OR REPLACE FUNCTION public.sync_doctor_record_from_profile()'), automation.indexOf('CREATE OR REPLACE FUNCTION public.enforce_doctor_profile_identity_write()'));
(async()=>{
 const db = new PGlite();
 await db.exec(`
 CREATE SCHEMA auth;
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
 CREATE TABLE public.organizations(id uuid PRIMARY KEY,is_active boolean,verification_status text);
 CREATE TABLE public.hospitals(id uuid PRIMARY KEY,organization_id uuid, verified boolean, verification_status text, provider_type text, status text, retired_at timestamptz, management_activation_pending boolean);
 CREATE TABLE public.profiles(id uuid PRIMARY KEY,email text,phone text,username text,first_name text,last_name text,full_name text,role text,organization_id uuid,provider_type text,bvn_verified boolean,address text,gender text,date_of_birth text,updated_at timestamptz DEFAULT now());
 CREATE TABLE public.doctors(profile_id uuid PRIMARY KEY,hospital_id uuid,name text,specialization text,email text,phone text,status text,is_available boolean,updated_at timestamptz DEFAULT now());
 `);
 await db.exec(rpc);await db.exec(sync);
 const id=()=>randomUUID();const a=id(),o=id(),o2=id(),h=id(),h2=id(),h3=id(),d=id(),d2=id(),unlinked=id(),orgAdmin=id(),missing=id(),nilRole=id();
 await db.query("INSERT INTO organizations VALUES ($1,true,'verified'),($2,true,'verified')",[o,o2]);
 await db.query("INSERT INTO hospitals VALUES ($1,$2,true,'verified','hospital','available',NULL,false),($3,$2,true,'verified','clinic','available',NULL,false),($4,$5,true,'verified','hospital','available',NULL,false)",[h,o,h2,h3,o2]);
 await db.query("INSERT INTO profiles(id,role,organization_id,provider_type,full_name) VALUES ($1,'admin',NULL,NULL,'admin'),($2,'org_admin',$3,NULL,'org admin'),($4,NULL,NULL,NULL,'missing role'),($5,'provider',$3,'doctor','ambiguous'),($6,'provider',$7,'doctor','sole'),($8,'viewer',$3,NULL,'unlinked')",[a,orgAdmin,o,nilRole,d,d2,o2,unlinked]);
 const doctor=async who=>(await db.query('SELECT hospital_id,name FROM doctors WHERE profile_id=$1',[who])).rows[0];
 assert.equal((await doctor(d)).hospital_id,null,'ambiguous must not infer');
 assert.equal((await doctor(d2)).hospital_id,h3,'sole verified clinical facility');
 await db.query("UPDATE hospitals SET retired_at=now() WHERE id=$1",[h2]);
 await db.query("UPDATE profiles SET full_name='still unassigned' WHERE id=$1",[d]);
 assert.equal((await doctor(d)).hospital_id,null,'existing unassigned must stay unassigned');
 await db.query("UPDATE doctors SET hospital_id=$1 WHERE profile_id=$2",[h,d]);
 await db.query("UPDATE profiles SET full_name='explicit' WHERE id=$1",[d]);
 assert.equal((await doctor(d)).hospital_id,h,'explicit association preserved');
 const actor=async who=>db.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[who]);
 const update=(who,patch)=>db.query('SELECT public.update_profile_by_admin($1,$2::jsonb) AS result',[who,JSON.stringify(patch)]);
 await actor(missing);await assert.rejects(update(d,{full_name:'bad'}),/Unauthorized/);
 await actor(nilRole);await assert.rejects(update(d,{full_name:'bad'}),/Unauthorized/);
 await actor(orgAdmin);
 await assert.rejects(update(d2,{full_name:'foreign'}),/Organization scope does not match/);
 await assert.rejects(update(d,{role:'viewer'}),/DOCTOR_IDENTITY_CONTINUITY_REQUIRED/);
 await actor(a);
 await assert.rejects(update(d,{role:'viewer'}),/DOCTOR_IDENTITY_CONTINUITY_REQUIRED/);
 await assert.rejects(update(d,{provider_type:'paramedic'}),/DOCTOR_IDENTITY_CONTINUITY_REQUIRED/);
 await assert.rejects(update(d,{organization_id:o2}),/DOCTOR_IDENTITY_CONTINUITY_REQUIRED/);
 await update(d,{full_name:'profile edit',role:'provider',provider_type:'doctor',organization_id:o});
 assert.equal((await doctor(d)).name,'profile edit');
 assert.equal((await doctor(d)).hospital_id,h);
 await update(unlinked,{role:'dispatcher'});
 const row=(await db.query('SELECT role FROM profiles WHERE id=$1',[unlinked])).rows[0];assert.equal(row.role,'dispatcher');
 const d3=id();await db.query("INSERT INTO profiles(id,role,organization_id,provider_type,full_name) VALUES($1,'provider',$2,'doctor','one eligible')",[d3,o]);
 assert.equal((await doctor(d3)).hospital_id,h,'retired facility excluded');
 await db.close();
 console.log('STAFF AUTHORITY ISOLATED PASS: missing/null actor denied, scope denial, continuity on role/type/org, ordinary profile edit, nonlinked role edit, ambiguous/unassigned/explicit/sole/retired facility logic.');
})().catch(e=>{console.error(e);process.exitCode=1});
