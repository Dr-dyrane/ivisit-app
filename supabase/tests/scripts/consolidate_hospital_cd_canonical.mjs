/* Consolidate final verified lifecycle SQL into canonical Core RPC pillar.
 * No network; run only in isolated App source tree. Deployment phase guard/hash
 * remains in temporary versioned artifacts, not fresh installation schema.
 */
import fs from 'node:fs';import assert from 'node:assert/strict';
const read=p=>fs.readFileSync(p,'utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const pillar='supabase/migrations/20260219010000_core_rpcs.sql';
const begin='-- BEGIN HOSPITAL C/D LIFECYCLE CONTRACT (2026-12-26)';
const end='-- END HOSPITAL C/D LIFECYCLE CONTRACT (2026-12-26)';
const candidate=read('supabase/docs/HOSPITAL_CD_JOINT_NARROW_CANDIDATE.sql');
const guardEnd=candidate.indexOf('END $catalog$;');
assert(guardEnd>=0);
let runtime=candidate.slice(guardEnd+'END $catalog$;'.length).trim();
const anchor="COALESCE(p.role='admin' AND h.organization_id=";
assert(runtime.includes(anchor));
runtime=runtime.replace(anchor,"COALESCE(p.role='admin' AND has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE') AND h.organization_id=");
assert(!runtime.includes('HOSPITAL_JOINT_CATALOG_CHANGED')&&!runtime.includes('md5(pg_get_functiondef'));
const current=read(pillar);
const existing=current.includes(begin);
const original=existing?current.slice(0,current.indexOf(begin)).trimEnd():current.trimEnd();
if(existing)assert(current.includes(end));
const consolidated=original+'\n\n'+begin+'\n-- Cross-pillar lifecycle contract: final-runtime authority, after all base tables and RPCs.\n-- App owns this block; deploy to an existing database only through reviewed staged deltas.\n'+runtime+'\n'+end+'\n';
if(process.argv.includes('--check'))assert.equal(current,consolidated);
else fs.writeFileSync(pillar,consolidated);
console.log('Canonical runtime consolidated; no network or migration application.');
