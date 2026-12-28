import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {stripTypeScriptTypes} from 'node:module';
import {requireLivePayoutReadiness} from '../../functions/payments/create-payout/readiness.mjs';
const organizationId='22222222-2222-4222-8222-222222222222',actorId='11111111-1111-4111-8111-111111111111',requestId='33333333-3333-4333-8333-333333333333';
const source=readFileSync(new URL('../../functions/payments/create-payout/index.ts',import.meta.url),'utf8').replace(/^import .*;\r?\n/gm,'');
function harness(opts={}) {
  const calls=[];
  const stripe={
    accounts:{retrieve:async id=>{calls.push('account:'+String(id));if(opts.providerFailure)throw Error('offline');return {id:id?opts.connectedId??id:'acct_platform',details_submitted:true,payouts_enabled:id?opts.connectedReady!==false:opts.platformReady!==false};}},
    balance:{retrieve:async (...args)=>({livemode:args.length?opts.connectedLive!==false:opts.platformLive!==false})},
    payouts:{create:async()=>{calls.push('send');if(opts.sendFailure)throw Error('timeout');return{id:'po_synthetic',amount:1000,currency:'usd'};}}
  };
  const supabaseClient={from:()=>({select:()=>({eq:()=>({single:async()=>({data:{role:opts.role||'org_admin',organization_id:opts.profileOrganization||organizationId}})})})})};
  const admin={from:()=>({select:()=>({eq:()=>({single:async()=>({data:{id:organizationId,stripe_account_id:opts.noAccount?null:'acct_connected'}})})})}),rpc:async name=>{calls.push(name);if(name==='reserve_organization_payout')return {data:{success:true,should_send:true,stripe_account_id:opts.changedAccount?'acct_changed':'acct_connected',status:'pending'}};return {data:{success:true,status:'pending'}}}};
  let handler;
  new Function('serve','isOptionsRequest','optionsResponse','jsonResponse','createStripeClient','requireAuthenticatedUser','createServiceClient','requireLivePayoutReadiness',stripTypeScriptTypes(source,{mode:'strip'}))(fn=>{handler=fn},()=>false,()=>{},(data,opts)=>({data,status:opts.status}),()=>stripe,async()=>({supabaseClient,user:{id:actorId}}),()=>admin,requireLivePayoutReadiness);
  return {calls,run:(action)=>handler({json:async()=>({amount:10,organization_id:organizationId,request_id:requestId,...(opts.expectedActor?{expected_actor_id:opts.expectedActor}:{}),...(action?{action}:{})})})};
}
test('readiness exact role and scope, no reserve/send',async()=>{const h=harness();const r=await h.run('readiness');assert.equal(r.data.ready,true);assert.equal(r.data.mode,'live');assert.equal(r.data.actorId,actorId);assert.equal(r.data.organizationId,organizationId);assert(!h.calls.includes('reserve_organization_payout'));});
for(const opts of [{platformReady:false},{connectedReady:false},{platformLive:false},{connectedLive:false},{noAccount:true},{connectedId:'acct_wrong'},{providerFailure:true},{role:'provider'},{profileOrganization:'wrong'},{expectedActor:'wrong'}]){
 test('fails before reservation: '+JSON.stringify(opts),async()=>{const h=harness(opts);const results=await Promise.all([h.run(),h.run()]);assert(results.every(r=>r.status===400));assert(!h.calls.includes('reserve_organization_payout'));assert(!h.calls.includes('send'));});
}
test('platform admin readiness denied before provider read',async()=>{const h=harness({role:'admin'});assert.equal((await h.run('readiness')).status,400);assert.equal(h.calls.length,0);});
test('fresh provider check before durable reservation and provider send',async()=>{const h=harness();await h.run();assert.deepEqual(h.calls,['account:undefined','account:acct_connected','reserve_organization_payout','send','apply_organization_payout_state']);});
test('reservation destination reassignment remains pending without sending',async()=>{const h=harness({changedAccount:true});const r=await h.run();assert.equal(r.status,202);assert.equal(r.data.reconciliationRequired,true);assert(!h.calls.includes('send'));});
test('ambiguous provider failure leaves same request pending',async()=>{const h=harness({sendFailure:true});const r=await h.run();assert.equal(r.status,202);assert.equal(r.data.requestId,requestId);assert.equal(r.data.reconciliationRequired,true);assert(!h.calls.includes('apply_organization_payout_state'));});
