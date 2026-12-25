/** Candidate provider reconciliation, mock-tested only. No live calls in this lab. */
export async function reconcileHeldCard({stripe,db,intentId}) {
  // DB atomically verifies service role, exactly linked bed card, and marks expired/terminal
  // checkout as cancelled BEFORE requesting provider cancel. New/reused intent delivery then rejects.
  const claim=await db.claim(intentId);
  if(!claim.eligible) return {state:'unchanged'};
  const {paymentId,requestId,userId,organizationId,amount,currency}=claim;
  const verify=p=>{
    if(!p||p.id!==intentId||p.amount!==amount||p.currency!==currency||
       p.metadata?.payment_id!==paymentId||p.metadata?.emergency_request_id!==requestId||
       p.metadata?.user_id!==userId||p.metadata?.organization_id!==organizationId)
      throw new Error('PROVIDER_ASSOCIATION_MISMATCH');
    return p;
  };
  let p=verify(await stripe.paymentIntents.retrieve(intentId));
  if(p.status!=='succeeded'&&p.status!=='canceled'){
    try {p=verify(await stripe.paymentIntents.cancel(intentId,{cancellation_reason:'abandoned'},{idempotencyKey:'bed-hold-cancel:'+paymentId}));}
    catch {p=verify(await stripe.paymentIntents.retrieve(intentId));}
  }
  if(p.status==='canceled'){
    await db.release(intentId,p);
    return {state:'released'};
  }
  if(p.status!=='succeeded')return {state:'pending_provider'};
  if(p.amount_received!==amount)throw new Error('PROVIDER_RECEIPT_MISMATCH');
  const ruling=await db.complete(intentId,p);
  if(ruling.success)return {state:'settled'};
  if(!ruling.requires_refund||ruling.payment_id!==paymentId||ruling.request_id!==requestId)throw new Error('REFUND_NOT_AUTHORIZED_BY_CONTRACT');
  // Query provider before retry: persistent metadata identifies exactly this compensating refund
  // even after Stripe's idempotency cache window. Unexpected earlier refunds require reconciliation.
  const matches=[];
  for await(const r of stripe.refunds.list({payment_intent:intentId,limit:100}))matches.push(r);
  if(matches.length>1||matches.some(r=>r.metadata?.ivisit_bed_hold_payment!==paymentId))throw new Error('REFUND_HISTORY_REQUIRES_REVIEW');
  let refund=matches[0];
  if(!refund){
    refund=await stripe.refunds.create({
      payment_intent:intentId,amount,
      ...(p.transfer_data?.destination?{reverse_transfer:true,...(p.application_fee_amount>0?{refund_application_fee:true}:{})}:{}),
      metadata:{ivisit_bed_hold_payment:paymentId}
    },{idempotencyKey:'bed-hold-refund:'+paymentId});
  }
  if(refund.amount!==amount||refund.currency!==currency||refund.payment_intent!==intentId||refund.metadata?.ivisit_bed_hold_payment!==paymentId)throw new Error('REFUND_PROOF_MISMATCH');
  if(refund.status==='succeeded'){
    await db.release(intentId,refund);
    return {state:'refunded'};
  }
  if(['failed','canceled'].includes(refund.status))throw new Error('REFUND_REQUIRES_REVIEW');
  return {state:'pending_refund'};
}
