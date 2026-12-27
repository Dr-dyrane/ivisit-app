import fs from 'node:fs';
import path from 'node:path';
import {createRequire} from 'node:module';
import {createHash} from 'node:crypto';
import assert from 'node:assert/strict';
const app=process.env.IVISIT_LINKED_APP_ROOT;
assert.ok(app&&fs.readFileSync(path.join(app,'supabase/.temp/project-ref'),'utf8').trim()==='dlwtcmhdzoklveihuhjf');
const require=createRequire(path.join(app,'package.json'));
const dotenv=require('dotenv');for(const file of ['.env.local','.env']) dotenv.config({path:path.join(app,file),quiet:true});
const url=process.env.EXPO_PUBLIC_SUPABASE_URL||process.env.SUPABASE_URL;
assert.equal(new URL(url).hostname.split('.')[0],'dlwtcmhdzoklveihuhjf');
assert.ok(process.argv.includes('--project-ref=dlwtcmhdzoklveihuhjf'));
const client=require('@supabase/supabase-js').createClient(url,process.env.SUPABASE_SERVICE_ROLE_KEY||process.env.EXPO_PUBLIC_SUPABASE_SERVICE_ROLE_KEY,{auth:{persistSession:false,autoRefreshToken:false}});
const dir='supabase/docs/ambulance-retirement/';
const read=n=>fs.readFileSync(dir+n,'utf8').replace(/\r/g,'');
const digest=(s,algorithm='sha256')=>createHash(algorithm).update(s).digest('hex');
const candidate=read('AMBULANCE_RETIREMENT_RELEASE_CANDIDATE.sql');
assert.equal(digest(candidate),'08c96c62a1b4a07b0ccfb24d50c965156cba17d9902c0bc656f5fcd112b9bcb1');
const old=read('AMBULANCE_RETIREMENT_LINKED_ROLLBACK.sql');
assert.equal(digest(old),'1f57f77d9278abce42516ff66a43253353878432d76625be3619fc72987688e2');
const oldGuard=old.match(/ IF (current_user IS DISTINCT FROM 'postgres'[\s\S]*?) THEN RAISE EXCEPTION 'AMBULANCE_LINKED_CATALOG_CHANGED'/)[1];
const fixture=old.match(/EXECUTE \$payload\$([\s\S]*?)\$payload\$;/)[1];
const versions=fs.readdirSync('supabase/migrations').filter(n=>n.endsWith('.sql')).map(n=>n.split('_')[0]).sort();
assert.equal(versions.length,11);
const history="(SELECT array_agg(version::text ORDER BY version::text) FROM supabase_migrations.schema_migrations) IS DISTINCT FROM ARRAY["+versions.map(v=>"'"+v+"'").join(',')+"]::text[]";
const funcs=[...candidate.matchAll(/CREATE OR REPLACE FUNCTION public\.(\w+)\([\s\S]*?\bAS \$\$([\s\S]*?)\$\$/gi)];
assert.equal(funcs.length,9);
const bodyChecks=funcs.map(m=>"NOT EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND proname='"+m[1]+"' AND md5(prosrc)='"+digest(m[2],'md5')+"')").join('\n OR ');
const triggers=[...candidate.matchAll(/^CREATE TRIGGER (\w+)[^;]*?\sON public\.(\w+)/gm)];
assert.equal(triggers.length,6);
const triggerChecks=triggers.map(m=>"NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public."+m[2]+"'::regclass AND tgname='"+m[1]+"' AND tgenabled='O' AND NOT tgisinternal)").join('\n OR ');
const installedGuard=`current_user IS DISTINCT FROM 'postgres' OR ${history}
 OR NOT EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='ambulances' AND column_name='retired_at' AND data_type='timestamp with time zone' AND is_nullable='YES' AND column_default IS NULL)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.ambulances'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT has_function_privilege('authenticated','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
 OR has_function_privilege('anon','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
 OR has_function_privilege('service_role','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
 OR has_table_privilege('authenticated','public.ambulances','DELETE') OR has_table_privilege('anon','public.ambulances','DELETE')
 OR has_table_privilege('service_role','public.ambulances','TRUNCATE') OR has_table_privilege('service_role','public.admin_audit_log','TRUNCATE')
 OR EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='ambulances' AND policyname='Org Admins delete idle ambulances')
 OR ${bodyChecks} OR ${triggerChecks}`;
const baselineGuard=oldGuard+' OR '+history;
const marker=(guard,label)=>`DO $$ BEGIN IF ${guard} THEN RAISE EXCEPTION '${label}_FAIL'; END IF; RAISE EXCEPTION '${label}_PASS'; END $$;`;
const deploy=`DO $release$ BEGIN PERFORM set_config('lock_timeout','3000',true); PERFORM set_config('statement_timeout','25000',true);
 IF ${baselineGuard} THEN RAISE EXCEPTION 'AMBULANCE_INSTALL_BASELINE_DRIFT'; END IF;
 EXECUTE $candidate$${candidate}$candidate$;
 IF ${installedGuard} THEN RAISE EXCEPTION 'AMBULANCE_INSTALL_POSTCHECK_FAILED'; END IF;
 IF EXISTS(SELECT 1 FROM public.ambulances WHERE retired_at IS NOT NULL) THEN RAISE EXCEPTION 'AMBULANCE_UNEXPECTED_RETIRED_ROWS'; END IF;
END $release$;`;
const installedFixture=`DO $outer$ BEGIN PERFORM set_config('lock_timeout','3000',true); PERFORM set_config('statement_timeout','25000',true);
 IF ${installedGuard} THEN RAISE EXCEPTION 'AMBULANCE_INSTALLED_CATALOG_CHANGED'; END IF;
 BEGIN EXECUTE $payload$${fixture}$payload$; RAISE SQLSTATE 'ZA001' USING MESSAGE='AMBULANCE_ROLLBACK_SUCCESS';
 EXCEPTION WHEN SQLSTATE 'ZA001' THEN IF SQLERRM<>'AMBULANCE_ROLLBACK_SUCCESS' THEN RAISE; END IF; END;
 IF ${installedGuard} THEN RAISE EXCEPTION 'AMBULANCE_INSTALLED_CATALOG_CHANGED_AFTER_FIXTURE'; END IF;
 RAISE EXCEPTION 'IVISIT_AMBULANCE_INSTALLED_ROLLBACK_PASS'; END $outer$;`;
async function sql(s){const {data,error}=await client.rpc('exec_sql',{sql:s});if(error)throw Error(error.message);return data;}
async function prove(s,label){const result=await sql(s);assert.ok(result?.error===label,JSON.stringify(result));return label;}
async function residue(installed){const result=await sql(read('AMBULANCE_RETIREMENT_LINKED_RESIDUE.sql'));const data=JSON.parse(result.error.slice('AMBULANCE_RESIDUE:'.length));for(const [k,v] of Object.entries(data)){assert.equal(v,k==='migration_count'?11:k==='retired_marker'||k==='retire_receiver'?installed:0,k)}return data;}
if(process.argv.includes('--diagnose-rollback')){
 const assertions=installedGuard.split(/\s+OR\s+(?=NOT EXISTS\(SELECT 1 FROM pg_proc|NOT EXISTS\(SELECT 1 FROM pg_trigger|\(SELECT array_agg|NOT EXISTS\(SELECT 1 FROM information_schema|NOT EXISTS\(SELECT 1 FROM pg_class|NOT has_function_privilege|has_function_privilege|has_table_privilege|EXISTS\(SELECT 1 FROM pg_policies)/);
 const probe=`DO $outer$ DECLARE v jsonb; BEGIN IF ${baselineGuard} THEN RAISE EXCEPTION 'DRIFT'; END IF; EXECUTE $candidate$${candidate}$candidate$; SELECT jsonb_build_array(${assertions.map(a=>'('+a+')').join(',')}) INTO v; RAISE EXCEPTION 'DIAG:%',v; END $outer$;`;
 const result=await sql(probe);console.log(result);console.log(assertions.map((a,i)=>[i,a]));process.exit(0);
}
const phase=process.argv.includes('--install')?'install':process.argv.includes('--postflight')?'postflight':'preflight';
const receipt={phase,project:'dlwtcmhdzoklveihuhjf',candidateSHA256:digest(candidate),deploySHA256:digest(deploy),installedFixtureSHA256:digest(installedFixture),at:new Date().toISOString()};
if(phase==='preflight'||phase==='install'){receipt.baseline=await prove(marker(baselineGuard,'AMBULANCE_BASELINE'),'AMBULANCE_BASELINE_PASS');receipt.residueBefore=await residue(false);if(phase==='install'){const result=await sql(deploy);assert.equal(result?.success,true,JSON.stringify(result));receipt.install=result;}}
if(phase==='postflight'||phase==='install'){receipt.catalog=await prove(marker(installedGuard,'AMBULANCE_INSTALLED_CATALOG'),'AMBULANCE_INSTALLED_CATALOG_PASS');receipt.residueInstalledBefore=await residue(true);receipt.fixture=await prove(installedFixture,'IVISIT_AMBULANCE_INSTALLED_ROLLBACK_PASS');receipt.residueInstalledAfter=await residue(true);}
fs.writeFileSync(dir+'AMBULANCE_RETIREMENT_'+phase.toUpperCase()+'_RECEIPT.json',JSON.stringify(receipt,null,2)+'\n');console.log(JSON.stringify(receipt,null,2));


