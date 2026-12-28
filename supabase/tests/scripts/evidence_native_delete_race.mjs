/* Native loopback only, exact evidence append + existing Storage RLS policy.
   No binary Storage API or hosted writes. */
import {createRequire} from 'node:module';
import {readFileSync,existsSync} from 'node:fs';
import {resolve} from 'node:path';
import {randomUUID} from 'node:crypto';
import assert from 'node:assert/strict';
const tool=process.env.RETIREMENT_PG_TOOL_DIR,dir=process.env.RETIREMENT_PG_DB_DIR;
if(!tool||!dir||existsSync(dir))throw Error('Require existing tooling and fresh disposable cluster');
const req=createRequire(resolve(tool,'package.json'));
const {default:EP}=await import(req.resolve('embedded-postgres').replace(/\\/g,'/').replace(/^([A-Z]):/,'file:///$1:'));
const {Client}=req('pg');
const port=55532,pg=new EP({databaseDir:dir,user:'postgres',password:'local-fixture-only',port,persistent:true,postgresFlags:['-h','127.0.0.1'],initdbFlags:['--encoding=UTF8'],onLog:()=>{}});
const cons=[];
const open=async()=>{const c=new Client({host:'127.0.0.1',port,user:'postgres',password:'local-fixture-only',database:'postgres',statement_timeout:8000});await c.connect();cons.push(c);return c};
const read=p=>readFileSync(p,'utf8').replace(/\r/g,'');
const pillar=read('supabase/migrations/20260219010000_core_rpcs.sql'),security=read('supabase/migrations/20260219000700_security.sql');
const fn=n=>{const i=pillar.indexOf('CREATE OR REPLACE FUNCTION public.'+n+'(');assert(i>=0);return pillar.slice(i,pillar.indexOf('$$;',i)+3)};
const fixture=read('supabase/tests/local/post-registration-evidence.test.mjs');
const vars=Object.fromEntries(['actor','other','staff','org','org2','facility','facility2','retired'].map(n=>[n,randomUUID()]));
const st=fixture.indexOf('await db.exec('),at=fixture.indexOf(String.fromCharCode(96),st),en=fixture.indexOf(String.fromCharCode(96),at+1);
const schema=fixture.slice(at+1,en).replace(/\$\{(\w+)\}/g,(_,k)=>vars[k]);
const login=async(c,id)=>{await c.query("select set_config('fixture.actor',$1,false)",[id]);await c.query('set role authenticated')};
const waitLock=async(observer,c)=>{for(let i=0;i<40;i++){if((await observer.query("select wait_event_type from pg_stat_activity where pid=$1",[c.processID])).rows[0]?.wait_event_type==='Lock')return;await new Promise(r=>setTimeout(r,50))}throw Error('No lock wait observed')};
try{
 await pg.initialise();await pg.start();
 const a=await open(),b=await open(),o=await open();
 await o.query('CREATE ROLE authenticated; CREATE ROLE anon; CREATE ROLE service_role;'+schema);
 await o.query("CREATE FUNCTION storage.foldername(text) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$select (string_to_array($1,'/'))[1:array_length(string_to_array($1,'/'),1)-1]$$; CREATE FUNCTION public.p_is_admin() RETURNS boolean LANGUAGE sql STABLE AS $$select false$$; GRANT USAGE ON SCHEMA storage,auth TO authenticated; GRANT SELECT,INSERT,DELETE ON storage.objects TO authenticated; GRANT SELECT ON organization_verification_documents TO authenticated; ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY");
 await o.query(security.slice(security.indexOf('-- BEGIN CONSOLE_ONBOARDING_STORAGE_POLICIES'),security.indexOf('-- END CONSOLE_ONBOARDING_STORAGE_POLICIES')));
 await o.query(fn('_retirement_lock_hospitals'));await o.query(fn('provision_console_organization'));
 await login(a,vars.actor);await login(b,vars.actor);
 const doc=()=>({storagePath:'onboarding/'+vars.actor+'/'+randomUUID()+'.pdf',documentType:'license',originalName:'license.pdf',mimeType:'application/pdf',sizeBytes:1024});
 const upload=async(d)=>a.query("insert into storage.objects values ('documents',$1,$2::jsonb)",[d.storagePath,JSON.stringify({mimetype:'application/pdf',size:1024})]);
 const append=(c,d)=>c.query('select provision_console_organization($1::jsonb) r',[JSON.stringify({action:'append_verification_evidence',organizationId:vars.org,facilityId:vars.facility,documents:[d]})]);
 const remove=(c,d)=>c.query("delete from storage.objects where bucket_id='documents' and name=$1 returning name",[d.storagePath]);
 const counts=async(d)=>(await o.query("select (select count(*)::int from storage.objects where name=$1) objects,(select count(*)::int from organization_verification_documents where storage_path=$1) docs",[d.storagePath])).rows[0];
 const first=doc();await upload(first);await b.query('begin');assert.equal((await remove(b,first)).rowCount,1);
 const pending=assert.rejects(append(a,first),/DOCUMENT_FILE_INVALID/);await waitLock(o,a);await b.query('commit');await pending;assert.deepEqual(await counts(first),{objects:0,docs:0});console.log('PASS delete-first: append waits and rejects absent file');
 const second=doc();await upload(second);await a.query('begin');assert.equal((await append(a,second)).rows[0].r.insertedCount,1);
 const removePending=remove(b,second);await waitLock(o,b);await a.query('commit');const result=await removePending;
 assert.equal(result.rowCount,0);
 const final=await counts(second);console.log('APPEND_FIRST',JSON.stringify({deleteRows:result.rowCount,...final}));
 assert.deepEqual(final,{objects:1,docs:1},'Evidence append/remove race leaves missing linked object');
 console.log('PASS append-first: linked object preserved');
 const third=doc();await upload(third);await login(b,vars.other);assert.equal((await b.query('select public.can_remove_unsubmitted_onboarding_evidence($1) ok',[third.storagePath])).rows[0].ok,false);assert.equal((await remove(b,third)).rowCount,0);await login(b,vars.actor);await b.query('begin isolation level repeatable read');assert.equal((await remove(b,third)).rowCount,0);await b.query('rollback');assert.equal((await remove(b,third)).rowCount,1);assert.deepEqual(await counts(third),{objects:0,docs:0});
 assert.equal((await remove(b,second)).rowCount,0);console.log('PASS unsubmitted own cleanup, foreign denial, submitted deletion denial');
}finally{for(const c of cons.reverse())await c.end().catch(()=>{});await pg.stop().catch(()=>{})}
