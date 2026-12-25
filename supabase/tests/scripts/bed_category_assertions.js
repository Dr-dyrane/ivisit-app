'use strict';

// The category matrix uses explicit canonical JSON buckets, not inferred
// "non-ICU = standard". Missing data must fail, not coerce to zero.
const BED_CATEGORIES = ['standard', 'icu', 'private', 'observation'];
const BED_STOCK_SELECT = 'id,available_beds,icu_beds_available,total_beds,bed_availability,status,dispatch_eligible,booking_eligible';
const BED_REQUEST_SELECT = 'id,status,payment_status,bed_type,bed_count,ambulance_id,responder_id,current_responder_assignment_id,total_cost';
const count = (value) => {
  if (value == null || value === '' || typeof value === 'boolean') return null;
  const number = Number(value);
  return Number.isSafeInteger(number) && number >= 0 ? number : null;
};
const bucket = (stock, type) => {
  const entry = stock?.bed_availability?.[type];
  return count(entry && typeof entry === 'object' ? entry.available ?? entry.count ?? entry.beds ?? entry.units ?? entry.value : entry);
};

function bedCategoryAssertions({ type, quantity, before, pending, active, released, pendingRequest, activeRequest, completedRequest }) {
  const baseline = bucket(before, type);
  const unchanged = (a, b, key) => bucket(a, key) !== null && bucket(a, key) === bucket(b, key);
  const selected = (row) => row?.bed_type === type && count(row?.bed_count) === quantity;
  const noDispatch = (row) => row?.ambulance_id === null && row?.responder_id === null && row?.current_responder_assignment_id === null;
  return {
    fixtureHasExplicitStock: baseline !== null && baseline >= quantity && BED_CATEGORIES.every(key => bucket(before, key) !== null),
    requestPreservesCategoryAndQuantity: selected(pendingRequest) && selected(activeRequest) && selected(completedRequest),
    pendingDoesNotReserve: count(before.available_beds) !== null && count(pending.available_beds) === count(before.available_beds) && BED_CATEGORIES.every(key => unchanged(before, pending, key)),
    totalDebitedByQuantity: count(before.available_beds) !== null && count(active.available_beds) === count(before.available_beds) - quantity,
    categoryDebitedByQuantity: baseline !== null && bucket(active, type) === baseline - quantity,
    otherCategoriesNotDebited: BED_CATEGORIES.filter(key => key !== type).every(key => unchanged(before, active, key)),
    icuColumnMatchesBucket: [before, pending, active, released].every(row => bucket(row, 'icu') !== null && count(row.icu_beds_available) === bucket(row, 'icu')),
    snapshotTotalMatchesColumn: [before, pending, active, released].every(row => count(row.available_beds) !== null && count(row.bed_availability?.available) === count(row.available_beds)),
    allStockRestored: count(before.available_beds) !== null && count(released.available_beds) === count(before.available_beds) && BED_CATEGORIES.every(key => unchanged(before, released, key)),
    capacityNotEdited: count(before.total_beds) !== null && [pending, active, released].every(row => count(row.total_beds) === count(before.total_beds)),
    dispatchAndBookingEligibilityUnchanged: before.dispatch_eligible === true && before.booking_eligible === true && [pending, active, released].every(row => row.status === before.status && row.dispatch_eligible === before.dispatch_eligible && row.booking_eligible === before.booking_eligible),
    bedNeverDispatchesAmbulance: [pendingRequest, activeRequest, completedRequest].every(noDispatch),
    selectedPriceMetadataPreserved: typeof before.bed_availability?.icu === 'object' && before.bed_availability.icu.price === 250 && [pending, active, released].every(row => row.bed_availability?.icu?.price === 250)
  };
}

module.exports = { BED_STOCK_SELECT, BED_REQUEST_SELECT, bedCategoryAssertions };
