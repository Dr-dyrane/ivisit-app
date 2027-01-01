/* W04 synthetic, in-memory PostgreSQL via existing PGlite installation.
 * Requires PGLITE_ENTRY pointing to an existing module. No credentials, network,
 * real rows, external effects, or migration execution beyond extracted local
 * table/function definitions. */
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import {resolve} from 'node:path';
if (!process.env.PGLITE_ENTRY) throw Error('PGLITE_ENTRY pointing to local existing PGlite required');
const {PGlite}=await import(pathToFileURL(resolve(process.env.PGLITE_ENTRY)).href);
const db=new PGlite(), root='supabase/migrations/';
const identity=readFileSync(root+'20260219000100_identity.sql','utf8');
const org=readFileSync(root+'20260219000200_org_structure.sql','utf8');
const core=readFileSync(root+'20260219010000_core_rpcs.sql','utf8');
const security=readFileSync(root+'20260219000700_security.sql','utf8');
const table=(s,n)=>{const m=s.match(new RegExp('CREATE TABLE IF NOT EXISTS public\\.'+n+' \\([\\s\\S]*?\\n\\);'));assert(m,n);return m[0];};
const header='CREATE OR REPLACE FUNCTION public.get_all_auth_users(';
const end='-- END SCOPED CONSOLE USERS DIRECTORY';
const body=core.slice(core.indexOf(header),core.indexOf(end)+end.length);
const admin=security.slice(security.indexOf('CREATE OR REPLACE FUNCTION public.p_is_admin()'),security.indexOf('-- 🛡️ RBAC: Console Access Control'));
const policy=security.slice(security.indexOf('CREATE POLICY "Profiles are readable by owner or admin"'),security.indexOf('-- RLS limits rows, not columns.'));
const u=n=>'00000000-0000-0000-0000-'+String(n).padStart(12,'0');
const a=u(1), b=u(2), c=u(3), d=u(4), rootAdmin=u(10), north=u(11), south=u(12), northDoctor=u(13), foreignDoctor=u(14), northPatient=u(15), northDriver=u(16), northViewer=u(17), dispatcher=u(18), unlinked=u(19), retired=u(20), inactive=u(21), northSponsor=u(22), northPlatform=u(23), northPending=u(24), noProfile=u(25), staleOrg=u(26);
const out=async(sql,params=[])=> (await db.query(sql,params)).rows;
const login=async (id,role='authenticated')=>{
 await db.exec('RESET ROLE');
 await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[id||'']);
 await db.exec('SET ROLE '+role);
};
const expectFail=async(fn,code)=>{
 let e;try{await fn()}catch(x){e=x}
 assert(e,'Expected database refusal');assert.equal(e.code,code,e.message);
};
const check=(label,fn)=>async()=>{await fn();console.log('PASS',label)};
const page=async(named='')=>(await out('select public.console_users_directory('+named+') as result'))[0].result;
const ids=r=>r.data.map(x=>x.id);
try {
 await db.exec(`CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS;
 CREATE SCHEMA auth;
 CREATE TABLE auth.users(id UUID PRIMARY KEY,email TEXT,phone TEXT,last_sign_in_at TIMESTAMPTZ,created_at TIMESTAMPTZ DEFAULT now(),raw_user_meta_data JSONB);
 CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$SELECT NULLIF(current_setting('request.jwt.claim.sub',true),'')::UUID$$;
 GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
 `);
 await db.exec(table(identity,'profiles'));
 await db.exec("ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS staff_departed_at TIMESTAMPTZ");
 await db.exec(table(org,'organizations'));
 await db.exec("ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY; GRANT SELECT ON public.profiles TO authenticated;");
 await db.exec(admin+policy+body);
 await db.exec(`INSERT INTO public.organizations(id,name,is_active) VALUES ('${a}','North',true), ('${b}','South',true), ('${c}','Inactive',false), ('${d}','Empty',true);`);
 const seed=async(id,role,oid,type=null,verified=false,status='complete',date='2026-11-10T00:00:00Z',left=null,name=role)=>{
   await out("INSERT INTO auth.users(id,email,last_sign_in_at,raw_user_meta_data) VALUES($1,$2,'2026-12-01T00:00:00Z','{\"secret-fixture\":true}')", [id,id+'@example.invalid']);
   await out(`INSERT INTO public.profiles(id,email,role,organization_id,provider_type,bvn_verified,onboarding_status,created_at,staff_departed_at,full_name,username,phone,address,date_of_birth,gender,payout_method_id,payout_method_last4,payout_method_brand,stripe_customer_id)
      VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$10,'555-fixture','private address','2000-01-01','x','pm_hidden','1234','Visa','private_customer')`,
      [id,id+'@example.invalid',role,oid,type,verified,status,date,left,name]);
 };
 await seed(rootAdmin,'admin',null);
 await seed(north,'org_admin',a);
 await seed(south,'org_admin',b);
 await seed(northDoctor,'provider',a,'doctor',true,'complete','2026-11-11T00:00:00Z',null,'Alpha Doctor');
 await seed(foreignDoctor,'provider',b,'doctor',true,'complete','2026-11-11T00:00:00Z',null,'Foreign Doctor');
 await seed(northPatient,'patient',a,null,false,'complete','2026-11-10T00:00:00Z',null,'Hidden Patient');
 await seed(northDriver,'provider',a,'driver',false,'pending','2026-11-12T00:00:00Z',null,'Beta Driver');
 await seed(northViewer,'viewer',a);
 await seed(dispatcher,'dispatcher',a);
 await seed(unlinked,'org_admin',null);
 await seed(retired,'org_admin',a,null,false,'complete','2026-11-10T00:00:00Z','2026-12-10T00:00:00Z');
 await seed(inactive,'org_admin',c);
 await seed(northSponsor,'sponsor',a);
 await seed(northPlatform,'admin',a);
 await seed(northPending,'provider',a,'doctor',false,'pending','2026-11-12T00:00:00Z',null,'Gamma Doctor');
 await seed(staleOrg,'org_admin',u(99));
 await out("INSERT INTO auth.users(id,email) VALUES($1,$2)",[noProfile,'no-profile@example.invalid']);
 const expected=[north,northDoctor,northDriver,northViewer,dispatcher,northPending];
 await check('same-org staff visible while direct RLS owner-only remains',async()=>{
   await login(north);
   assert.deepEqual((await out('select id from profiles where id=$1',[northDoctor])),[]);
   assert.deepEqual((await out('select id from profiles')).map(x=>x.id),[north]);
   const result=await page(); assert.equal(result.count,expected.length);
   assert.deepEqual(ids(result).sort(),expected.slice().sort());
   assert.deepEqual(result.stats,{total:6,provider:3,org_admin:1,patient:0,verified:1});
   assert.equal(result.statsError,null);
   const doctor=result.data.find(p=>p.id===northDoctor);
   for (const key of ['id','email','phone','role','organization_name','organization_id','last_sign_in_at','display_id','created_at','updated_at','staff_departed_at']) assert(Object.hasOwn(doctor,key),key);
   for (const key of ['address','date_of_birth','gender','payout_method_id','payout_method_last4','payout_method_brand','stripe_customer_id','raw_user_meta_data']) assert(!Object.hasOwn(doctor,key),key);
   assert.equal(doctor.organization_name,'North');
 })();
 await check('explicit own organization equals server-derived scope; foreign organization denied',async()=>{
   await login(north);
   assert.deepEqual(await page("p_organization_id => '"+a+"'"),await page());
   await expectFail(()=>page("p_organization_id => '"+b+"'"),'42501');
 })();
 await check('foreign, hidden patient, departed, sponsor, platform, nonexistent record indistinguishable',async()=>{
   await login(north);
   for (const id of [foreignDoctor,northPatient,retired,northSponsor,northPlatform,u(99)]) {
     const r=await page("p_record_id => '"+id+"'"); assert.equal(r.count,0);assert.deepEqual(r.data,[]);
   }
   const hit=await page("p_record_id => '"+northDoctor+"'");assert.equal(hit.count,1);assert.deepEqual(ids(hit),[northDoctor]);
 })();
 await check('stable exact paging and same-snapshot KPI counts',async()=>{
   await login(north);
   const base=await page("p_sort_key=>'created_at',p_sort_direction=>'desc'");
   const p1=await page("p_sort_key=>'created_at',p_sort_direction=>'desc',p_limit=>2");
   const p2=await page("p_sort_key=>'created_at',p_sort_direction=>'desc',p_limit=>2,p_offset=>2");
   const p3=await page("p_sort_key=>'created_at',p_sort_direction=>'desc',p_limit=>2,p_offset=>4");
   assert.deepEqual([...ids(p1),...ids(p2),...ids(p3)],ids(base));
   assert.equal(new Set(ids(base)).size,expected.length);assert.equal(p3.count,6);
   assert.deepEqual(await page("p_sort_key=>'created_at',p_sort_direction=>'desc',p_limit=>120"),base);
   for (const r of [p1,p2,p3]) assert.deepEqual(r.stats,base.stats);
 })();
 await check('roles, verified, onboarding and forceEmpty do not change KPI scope',async()=>{
   await login(north);
   const r=await page("p_roles=>ARRAY['provider'],p_verified=>true,p_onboarding_status=>'complete'");
   assert.deepEqual(ids(r),[northDoctor]);assert.equal(r.count,1);assert.equal(r.stats.provider,3);assert.equal(r.stats.total,6);
   const x=await page("p_force_empty=>true");assert.equal(x.count,0);assert.equal(x.stats.total,6);assert.deepEqual(x.data,[]);
 })();
 await check('provider/date/search criteria apply equally to list and KPI counts',async()=>{
   await login(north);
   const r=await page("p_provider_types=>ARRAY['doctor'],p_created_from=>'2026-11-11T00:00:00Z',p_created_through=>'2026-11-12T23:59:59.999Z',p_search=>'Doctor'");
   assert.deepEqual(ids(r).sort(),[northDoctor,northPending].sort());assert.equal(r.stats.provider,2);assert.equal(r.count,2);
   const r2=await page("p_search=>'Alpha%_Doctor'");assert.equal(r2.count,0); // normalized literal separator, no wildcard expansion
   const r3=await page("p_search=>'alpha_doctor'");assert.deepEqual(ids(r3),[northDoctor]);
   assert.equal((await page("p_search=>'Foreign Doctor'")).count,0);
 })();
 await check('platform admin explicit scope allowed, invalid org denied, limited sensitive fields',async()=>{
   await login(rootAdmin);
   assert((await page()).count>expected.length);
   const r=await page("p_organization_id=>'"+a+"'");
   assert(ids(r).includes(northPatient));assert(!ids(r).includes(foreignDoctor));
   const doc=r.data.find(x=>x.id===northDoctor);
   assert.equal(doc.address,'private address');assert.equal(doc.payout_method_last4,'1234');
   for (const key of ['payout_method_id','stripe_customer_id','raw_user_meta_data']) assert(!Object.hasOwn(doc,key),key);
   assert.equal((await page("p_organization_id=>'"+d+"'")).count,0);
   await expectFail(()=>page("p_organization_id=>'"+u(99)+"'"),'22023');
 })();
 await check('provider, dispatcher, viewer, patient, sponsor, unlinked, inactive, departed, missing actor denied',async()=>{
   for (const id of [northDoctor,dispatcher,northViewer,northPatient,northSponsor,unlinked,inactive,retired,noProfile,staleOrg]) {
     await login(id);await expectFail(()=>page(),'42501');
   }
 })();
 await check('anon and service_role lack execution privilege',async()=>{
   for(const role of ['anon','service_role']){await login(rootAdmin,role);await expectFail(()=>page(),'42501')}
   await login(null);await expectFail(()=>page(),'42501');
 })();
 await check('invalid limit, offset, enum, sorting and dates fail closed',async()=>{
   await login(north);
   for(const input of ["p_limit=>0","p_limit=>121","p_offset=>-1","p_sort_key=>'x'","p_sort_direction=>'n/a'","p_roles=>ARRAY['unknown']","p_roles=>ARRAY[NULL]::text[]","p_provider_types=>ARRAY['unknown']","p_onboarding_status=>'invalid'","p_created_from=>'2026-12-01',p_created_through=>'2026-11-01'","p_force_empty=>NULL"]) await expectFail(()=>page(input),'22023');
 })();
 await check('legacy receiver preserves admin fields and rejects cross-org/unlinked',async()=>{
   await login(rootAdmin);let rows=await out('select * from public.get_all_auth_users($1)',[a]);assert(rows.some(r=>r.id===northDoctor&&r.raw_user_meta_data['secret-fixture']===true));
   await login(north);rows=await out('select * from public.get_all_auth_users()');
   assert.deepEqual(rows.map(r=>r.id).sort(),expected.slice().sort());assert(rows.every(r=>Object.keys(r.raw_user_meta_data).length===0));
   await expectFail(()=>out('select * from public.get_all_auth_users($1)',[b]),'42501');
   await login(dispatcher);assert.deepEqual((await out('select id from public.get_all_auth_users()')).map(r=>r.id).sort(),expected.slice().sort());
   await login(unlinked);await expectFail(()=>out('select * from public.get_all_auth_users()'),'42501');
   await login(rootAdmin,'service_role');await expectFail(()=>out('select * from public.get_all_auth_users()'),'42501');
 })();
 console.log('W04 11 groups pass — in-memory fixture only; no hosted calls.');
}finally{await db.close()}
