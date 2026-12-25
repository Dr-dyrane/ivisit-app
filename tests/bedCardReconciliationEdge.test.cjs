const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const ts=require('typescript');
const respond=(body,opts={})=>new Response(JSON.stringify(body),{status:opts.status||200});
const load=(file,mod)=>{
  const {outputText}=ts.transpileModule(fs.readFileSync(file,'utf8'),{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2022}});
  const module={exports:{}};
  new Function('require','module','exports',outputText)(id=>{if(!(id in mod))throw Error('Unexpected import '+id);return mod[id]},module,module.exports);
  return module.exports;
};
function webhook({type='payment_intent.succeeded',requestType='bed',hold='pi_test',paymentStatus='pending',currentStatus='succeeded',ruling={success:true},reconcileState='refunded'}={}){
  let handler;const calls=[];
  const intent={id:'pi_test',status:'succeeded',application_fee_amount:625};
  const payment={id:'payment',emergency_request_id:'request',metadata:{},payment_method:'card',status:paymentStatus,ivisit_fee_amount:6.25};
  const admin={
    from(table){return {select(){return this},eq(){return this},maybeSingle:async()=>({data:table==='payments'?payment:{service_type:requestType,card_bed_hold_intent_id:hold},error:null})}},
    async rpc(name,args){calls.push([name,args]);return {error:null,data:name==='claim_stripe_webhook_event'?{success:true,should_process:true,claim_token:'claim',attempts:1,disposition:'claimed'}:name==='complete_card_payment'?ruling:{success:true}}}
  };
  load('supabase/functions/webhooks/stripe-webhook/index.ts',{
    'https://deno.land/std@0.168.0/http/server.ts':{serve:fn=>handler=fn},
    'https://esm.sh/stripe@12.0.0?target=deno':{},
    '../../_shared/http/cors.ts':{jsonResponse:respond,optionsResponse:()=>respond({})},
    '../../_shared/http/request.ts':{isOptionsRequest:()=>false},
    '../../_shared/supabase/clients.ts':{createServiceClient:()=>admin},
    '../../_shared/payments/stripe.ts':{
      constructStripeWebhookEvent:async()=>({id:'event',type,data:{object:intent}}),
      createStripeClient:()=>({paymentIntents:{retrieve:async()=>({...intent,status:currentStatus})}})
    },
    '../../_shared/payments/cardBedReconciliation.ts':{reconcileCardBed:async()=>{calls.push(['reconcile']);return {state:reconcileState}}}
  });
  return {calls,run:()=>handler(new Request('https://local.invalid',{method:'POST',headers:{'stripe-signature':'fixture'},body:'{}'}))};
}
test('success receipt does not reconcile an ordinary payment',async()=>{
 const f=webhook();assert.equal((await f.run()).status,200);
 assert.ok(f.calls.some(([n])=>n==='complete_card_payment'));assert.ok(!f.calls.some(([n])=>n==='reconcile'));
});
test('late captured bed uses refund authority before completing receipt',async()=>{
 const f=webhook({ruling:{success:false,requires_refund:true}});assert.equal((await f.run()).status,200);
 assert.deepEqual(f.calls.map(([n])=>n),['claim_stripe_webhook_event','complete_card_payment','reconcile','complete_stripe_webhook_event']);
});
test('pending provider reconciliation requests retry rather than consuming receipt',async()=>{
 const f=webhook({ruling:{success:false,requires_refund:true},reconcileState:'pending_refund'});
 assert.equal((await f.run()).status,500);assert.ok(f.calls.some(([n])=>n==='fail_stripe_webhook_event'));
 assert.ok(!f.calls.some(([n])=>n==='complete_stripe_webhook_event'));
});
test('stale failure after provider success settles instead of marking declined',async()=>{
 const f=webhook({type:'payment_intent.payment_failed',currentStatus:'succeeded'});assert.equal((await f.run()).status,200);
 assert.ok(f.calls.some(([n])=>n==='complete_card_payment'));assert.ok(!f.calls.some(([n])=>n==='fail_card_payment'));
});
test('processing retry keeps held stock and avoids terminal decline',async()=>{
 const f=webhook({type:'payment_intent.payment_failed',currentStatus:'processing'});assert.equal((await f.run()).status,200);
 assert.ok(!f.calls.some(([n])=>n==='fail_card_payment'||n==='reconcile'));
});
test('actual decline claims reconciliation; ambulance follows legacy failure path',async()=>{
 const f=webhook({type:'payment_intent.payment_failed',currentStatus:'requires_payment_method'});assert.equal((await f.run()).status,200);assert.ok(f.calls.some(([n])=>n==='reconcile'));
 const a=webhook({type:'payment_intent.payment_failed',requestType:'ambulance',hold:null});assert.equal((await a.run()).status,200);assert.ok(a.calls.some(([n])=>n==='fail_card_payment'));assert.ok(!a.calls.some(([n])=>n==='reconcile'));
});
test('refunded payment ignores stale failed event',async()=>{
 const f=webhook({type:'payment_intent.payment_failed',paymentStatus:'refunded'});assert.equal((await f.run()).status,200);assert.ok(!f.calls.some(([n])=>n==='fail_card_payment'));
});
test('scheduled worker rejects missing or wrong secret, processes only bounded queue',async()=>{
 let handler,dbCalls=0,processed=[];
 load('supabase/functions/payments/reconcile-card-beds/index.ts',{
   'https://deno.land/std@0.168.0/http/server.ts':{serve:fn=>handler=fn},
   '../../_shared/env/env.ts':{getEnv:()=> 'test-only-secret'},
   '../../_shared/supabase/clients.ts':{createServiceClient:()=>({rpc:async(n,args)=>{dbCalls++;assert.equal(n,'list_card_bed_reconciliations');assert.equal(args.p_limit,25);return {data:[{intent_id:'pi-a'},{intent_id:'pi-b'}]}}})},
   '../../_shared/payments/stripe.ts':{createStripeClient:()=>({})},
   '../../_shared/http/cors.ts':{jsonResponse:respond},
   '../../_shared/payments/cardBedReconciliation.ts':{reconcileCardBed:async(_a,_s,pi)=>{processed.push(pi);return{state:'released'}}}
 });
 const make=(auth,method='POST')=>new Request('https://local.invalid',{method,headers:auth?{Authorization:auth}:{}});
 assert.equal((await handler(make(null))).status,401);
 assert.equal((await handler(make('Bearer wrong'))).status,401);
 assert.equal(dbCalls,0);
 assert.equal((await handler(make('Bearer test-only-secret'))).status,200);
 assert.equal(dbCalls,1);assert.deepEqual(processed,['pi-a','pi-b']);
});
