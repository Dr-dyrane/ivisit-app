/* Offline emitter; no live connection. Source candidate from reviewed donors. */
import fs from 'node:fs';import assert from 'node:assert/strict';
const base='supabase/docs/ambulance-retirement/', core='supabase/migrations/20260219010000_core_rpcs.sql';
const read=p=>fs.readFileSync(p,'utf8').replace(/^\uFEFF/,'').replace(/\r/g,'');
const replace=(s,a,b)=>{assert(s.includes(a),a);return s.replace(a,()=>b)};
export function extractFunction(s,n){
 const start=s.indexOf('CREATE OR REPLACE FUNCTION public.'+n+'(');
 assert(start>=0,n);
 const dollar=s.indexOf('$$',start),end=s.indexOf('$$',dollar+2),finish=s.indexOf(';',end);
 assert(dollar>start&&end>dollar&&finish>end,n);
 return s.slice(start,finish+1);
}
const c=read(core);
let near=extractFunction(c,'nearby_ambulances');
if(!near.includes('a.retired_at IS NULL'))near=replace(near,"AND a.status = 'available'","AND a.status = 'available'\n      AND a.retired_at IS NULL");
let snap=extractFunction(c,'ambulance_dispatch_readiness_snapshot');
if(!snap.includes("jsonb_build_array('ambulance_retired')")){
 snap=replace(snap,"    v_staffed := v_ambulance.profile_id IS NOT NULL","    v_status_ready := v_status_ready AND v_ambulance.retired_at IS NULL;\n    IF v_ambulance.retired_at IS NOT NULL THEN v_reasons := v_reasons || jsonb_build_array('ambulance_retired'); END IF;\n    v_staffed := v_ambulance.profile_id IS NOT NULL");
}
let staff=extractFunction(c,'staff_ambulance_responder');
if(!staff.includes("RAISE EXCEPTION 'AMBULANCE_RETIRED'"))staff=replace(staff,"    IF v_ambulance.current_call IS NOT NULL","    IF v_ambulance.retired_at IS NOT NULL THEN RAISE EXCEPTION 'AMBULANCE_RETIRED' USING ERRCODE='42501'; END IF;\n\n    IF v_ambulance.current_call IS NOT NULL");
let offer=extractFunction(c,'offer_responder_assignment');
if(!offer.includes("'code','AMBULANCE_RETIRED'"))offer=replace(offer,"    IF v_request.current_responder_assignment_id IS NOT NULL THEN","    IF v_ambulance.retired_at IS NOT NULL THEN RETURN jsonb_build_object('success',false,'error','Ambulance retired','code','AMBULANCE_RETIRED'); END IF;\n\n    IF v_request.current_responder_assignment_id IS NOT NULL THEN");
const fence=read(base+'ambulance-retirement-fence.candidate.sql'),authority=read(base+'ambulance-retirement-authority.candidate.sql'),cmd=read(base+'ambulance-retirement-command.candidate.sql');
const output=[fence,authority,near,snap,staff,offer,cmd].join('\n\n')+'\n';
const file=base+'AMBULANCE_RETIREMENT_RELEASE_CANDIDATE.sql';
if(process.argv.includes('--check'))assert.equal(read(file),output);
else fs.writeFileSync(file,output);
if(process.argv.includes('--consolidate')){
 const logistic='supabase/migrations/20260219000300_logistics.sql',security='supabase/migrations/20260219000700_security.sql',mark='-- BEGIN VERIFIED AMBULANCE RETIREMENT COLUMN';
 const lc=read(logistic),sc=read(security);
 assert(!lc.includes(mark)&&!sc.includes('-- BEGIN AMBULANCE_RETIREMENT_AUTHORITY')&&!c.includes('-- BEGIN AMBULANCE_RETIREMENT_COMMAND'));
 fs.writeFileSync(logistic,lc.trimEnd()+'\n\n'+mark+'\n'+fence.slice(fence.indexOf('ALTER TABLE'),fence.indexOf('-- Reserved, immutable')).trimEnd()+'\n-- END VERIFIED AMBULANCE RETIREMENT COLUMN\n');
 fs.writeFileSync(security,sc.trimEnd()+'\n\n'+authority.trimEnd()+'\n');
 let cc=c;for(const [n,body] of Object.entries({nearby_ambulances:near,ambulance_dispatch_readiness_snapshot:snap,staff_ambulance_responder:staff,offer_responder_assignment:offer}))cc=replace(cc,extractFunction(cc,n),body);
 const coreFence=fence.slice(fence.indexOf('-- Reserved, immutable'));
 fs.writeFileSync(core,cc.trimEnd()+'\n\n-- BEGIN VERIFIED AMBULANCE RETIREMENT CROSS-PILLAR FENCE\n'+coreFence+'\n'+cmd.trimEnd()+'\n');
}
console.log('Generated exact ambulance retirement runtime; no network.');