const { test } = require('node:test');
const assert = require('node:assert/strict');
const { bedCategoryAssertions } = require('../supabase/tests/scripts/bed_category_assertions');
const copy = object => structuredClone(object);

function fixture(type, quantity) {
  const before = {available_beds:5,icu_beds_available:2,total_beds:10,status:'available',dispatch_eligible:true,booking_eligible:true,
    bed_availability:{available:5,total:10,standard:1,icu:{available:2,price:250},private:1,observation:1}};
  const active = copy(before);
  active.available_beds -= quantity;
  active.bed_availability.available -= quantity;
  if (type === 'icu') {
    active.icu_beds_available -= quantity;
    active.bed_availability.icu.available -= quantity;
  } else active.bed_availability[type] -= quantity;
  const req = {bed_type:type,bed_count:String(quantity),ambulance_id:null,responder_id:null,current_responder_assignment_id:null};
  return {type,quantity,before,pending:copy(before),active,released:copy(before),
    pendingRequest:copy(req),activeRequest:copy(req),completedRequest:copy(req)};
}
for (const [type, quantity] of [['icu',2],['standard',1],['private',1],['observation',1]]) {
  test('category matrix accepts correct '+type+' lifecycle', () => {
    assert.ok(Object.values(bedCategoryAssertions(fixture(type,quantity))).every(v=>v===true));
  });
}
test('matrix catches the original aggregate-only false positive', () => {
  const f=fixture('icu',1);
  f.active.icu_beds_available=2;
  f.active.bed_availability=copy(f.before.bed_availability);
  f.pendingRequest.bed_type=null;
  f.pendingRequest.bed_count=null;
  const result=bedCategoryAssertions(f);
  assert.equal(result.totalDebitedByQuantity,true);
  assert.equal(result.categoryDebitedByQuantity,false);
  assert.equal(result.snapshotTotalMatchesColumn,false);
  assert.equal(result.requestPreservesCategoryAndQuantity,false);
});
test('matrix rejects sibling bucket drift, double release, dispatch regression and missing snapshots', () => {
  const f=fixture('icu',2);
  f.active.bed_availability.standard=0;
  f.released.available_beds=7;
  f.released.dispatch_eligible=false;
  f.activeRequest.ambulance_id='synthetic-id';
  delete f.pending.bed_availability.icu;
  const result=bedCategoryAssertions(f);
  for(const key of ['otherCategoriesNotDebited','allStockRestored','dispatchAndBookingEligibilityUnchanged','bedNeverDispatchesAmbulance','pendingDoesNotReserve','icuColumnMatchesBucket']) assert.equal(result[key],false,key);
});
