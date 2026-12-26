-- Additive review-only overlay AFTER normalized discovery fence. Keep legitimate
-- organization-wide money independent of any one retired facility.
BEGIN;
DO $$ BEGIN
 IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes'
 THEN RAISE EXCEPTION 'Disposable fixture required'; END IF;
END $$;

-- Canonical metadata is snake_case. Legacy/Edge JSON additionally uses camelCase.
-- Match only explicit identity keys in known payment/ledger metadata envelopes.
CREATE FUNCTION public._retirement_explicit_finance_ids(j jsonb) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
WITH docs AS (
 SELECT j AS d UNION ALL SELECT j->'metadata' UNION ALL SELECT j->'provider_response'->'metadata'
 UNION ALL SELECT j->'provider_response'->'data'->'object'->'metadata'
 UNION ALL SELECT j->'metadata'->'stripe_payout'->'metadata'
), ids AS (
 SELECT public._retirement_uuid_or_null(d->>'hospitalId') AS id FROM docs
 UNION SELECT public._retirement_uuid_or_null(d->>'facilityId') FROM docs
 UNION SELECT public._retirement_uuid_or_null(d->>'hospital_id') FROM docs
 UNION SELECT public._retirement_uuid_or_null(d->>'facility_id') FROM docs
)
SELECT COALESCE(array_agg(h.id),ARRAY[]::uuid[]) FROM public.hospitals h WHERE h.id IN(SELECT id FROM ids);
$$;
REVOKE ALL ON FUNCTION public._retirement_explicit_finance_ids(jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- A known organization payout is not a hospital transaction. Exact donor:
-- finance.sql apply_stripe_payout_paid, Stripe payout.paid webhook. The service
-- RPC's original optional provider_response may be {}. Do not require new
-- fields from installed legacy clients or infer facility from the org wallet.
CREATE FUNCTION public._retirement_is_org_only_finance(j jsonb, n text, oid uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT COALESCE(CASE
 WHEN n='wallet_ledger' AND j->>'transaction_type'='payout' THEN
  j->>'reference_id' IS NULL AND (j->>'amount')::numeric<0
  AND j->'metadata'->>'source'='stripe-webhook'
  AND j->>'external_reference' ~ '^po_[A-Za-z0-9]+$'
  AND EXISTS(SELECT 1 FROM public.organization_wallets w JOIN public.organizations o ON o.id=w.organization_id
    WHERE w.id=public._retirement_uuid_or_null(j->>'wallet_id') AND o.id=oid
    AND o.stripe_account_id=j->'metadata'->>'stripe_account_id')
  AND j->>'idempotency_key'=('stripe:payout:'||(j->'metadata'->>'stripe_account_id')||':'||(j->>'external_reference'))
  AND (j->'metadata'->'stripe_payout'->>'id' IS NULL OR j->'metadata'->'stripe_payout'->>'id'=j->>'external_reference')
 -- Legacy dispatch may be scoped to an organization before assigning hospital.
 -- A real exact request relationship, not a free-form metadata claim, is required.
 WHEN n='payments' THEN EXISTS(
   SELECT 1 FROM public.emergency_requests e WHERE e.id=public._retirement_uuid_or_null(j->>'emergency_request_id')
   AND e.hospital_id IS NULL AND e.dispatch_organization_id=oid
   AND e.ambulance_id IS NULL AND e.assigned_doctor_id IS NULL
 )
 WHEN n='wallet_ledger' THEN EXISTS(
   SELECT 1 FROM public.payments p JOIN public.emergency_requests e ON e.id=p.emergency_request_id
   WHERE p.id=public._retirement_uuid_or_null(j->>'reference_id')
   AND p.organization_id=oid AND e.dispatch_organization_id=oid AND e.hospital_id IS NULL
   AND e.ambulance_id IS NULL AND e.assigned_doctor_id IS NULL
 )
 ELSE false END,false);
$$;
REVOKE ALL ON FUNCTION public._retirement_is_org_only_finance(jsonb,text,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- A single shared org-finance key serializes truly unclassified org money with
-- final approval. No unrelated organization facility rows locked.
CREATE OR REPLACE FUNCTION public._retirement_indirect_fence() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE olddoc jsonb; newdoc jsonb; j jsonb; ids uuid[]:=ARRAY[]::uuid[]; resolved uuid[]; orgs uuid[]:=ARRAY[]::uuid[]; org_id uuid; h record; k bigint;
BEGIN
 IF TG_OP<>'INSERT' THEN olddoc:=to_jsonb(OLD); END IF;
 IF TG_OP<>'DELETE' THEN newdoc:=to_jsonb(NEW); END IF;
 FOREACH j IN ARRAY ARRAY[olddoc,newdoc] LOOP
  IF j IS NULL THEN CONTINUE; END IF;
  resolved:=public._retirement_scope_refs(j,TG_TABLE_NAME);
  IF TG_TABLE_NAME IN ('payments','wallet_ledger') THEN resolved:=resolved||public._retirement_explicit_finance_ids(j); END IF;
  ids:=ids||resolved;
  org_id:=NULL;
  IF TG_TABLE_NAME='payments' THEN org_id:=(j->>'organization_id')::uuid;
  ELSIF TG_TABLE_NAME='wallet_ledger' THEN
   SELECT organization_id INTO org_id FROM public.organization_wallets WHERE id=public._retirement_uuid_or_null(j->>'wallet_id');
  END IF;
  -- A payment in an old org linked only to a different org's facility
  -- after a cross-org move is still ambiguous for its settlement org.
  IF org_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=ANY(resolved) AND organization_id=org_id)
    AND NOT public._retirement_is_org_only_finance(j,TG_TABLE_NAME,org_id) THEN orgs:=orgs||org_id; END IF;
 END LOOP;
 PERFORM public._retirement_lock_hospitals(ids);
 FOR h IN SELECT id,retired_at FROM public.hospitals WHERE id=ANY(ids) ORDER BY id FOR SHARE LOOP
  IF h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Retired facility financial or clinical association denied' USING ERRCODE='42501'; END IF;
 END LOOP;
 IF cardinality(orgs)>0 THEN
  -- Read committed is required for fresh marker after waiting on finance lock;
  -- exact known facility links independently use FOR SHARE above under any isolation.
  IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'Unclassified organization money requires fresh read committed transaction' USING ERRCODE='40001'; END IF;
  FOR k IN SELECT DISTINCT hashtextextended('hospital-retirement-org-finance:'||o::text,0) FROM unnest(orgs) o ORDER BY 1 LOOP
   PERFORM pg_advisory_xact_lock_shared(k);
  END LOOP;
  IF EXISTS(SELECT 1 FROM public.hospitals WHERE organization_id=ANY(orgs) AND retired_at IS NOT NULL) THEN
   RAISE EXCEPTION 'Unclassified organization money may reference retired facility' USING ERRCODE='42501';
  END IF;
 END IF;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public._retirement_indirect_fence() FROM PUBLIC,anon,authenticated,service_role;

-- Override broad historical org-level blockers only for canonical, proved
-- organization-only entries. Keep explicit links (including camelCase).
ALTER FUNCTION public._retirement_unused_scope_blockers(uuid) RENAME TO _retirement_unused_scope_blockers_normalized;
CREATE FUNCTION public._retirement_unused_scope_blockers(hid uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT public._retirement_unused_scope_blockers_normalized(hid)||jsonb_build_object(
 'ambiguous_org_payment',(SELECT count(*) FROM public.payments p JOIN public.hospitals h ON h.organization_id=p.organization_id WHERE h.id=hid
   AND NOT EXISTS(SELECT 1 FROM public.hospitals x WHERE x.organization_id=p.organization_id AND x.id=ANY(public._retirement_scope_refs(to_jsonb(p),'payments')||public._retirement_explicit_finance_ids(to_jsonb(p))))
   AND NOT public._retirement_is_org_only_finance(to_jsonb(p),'payments',h.organization_id)),
 'unresolved_org_ledger',(SELECT count(*) FROM public.wallet_ledger w JOIN public.organization_wallets ow ON ow.id=w.wallet_id JOIN public.hospitals h ON h.organization_id=ow.organization_id WHERE h.id=hid
   AND NOT EXISTS(SELECT 1 FROM public.hospitals x WHERE x.organization_id=ow.organization_id AND x.id=ANY(public._retirement_scope_refs(to_jsonb(w),'wallet_ledger')||public._retirement_explicit_finance_ids(to_jsonb(w))))
   AND NOT public._retirement_is_org_only_finance(to_jsonb(w),'wallet_ledger',h.organization_id)),
 'explicit_finance_payment',(SELECT count(*) FROM public.payments p WHERE hid=ANY(public._retirement_explicit_finance_ids(to_jsonb(p)))),
 'explicit_finance_ledger',(SELECT count(*) FROM public.wallet_ledger w WHERE hid=ANY(public._retirement_explicit_finance_ids(to_jsonb(w)))),
 -- Actual canonical duplicate visit reconciliation preserves removed visit in
 -- admin audit. Count this retained history without exposing the snapshot.
 'reconciled_visit_history',(SELECT count(*) FROM public.admin_audit_log a WHERE a.action='reconcile_duplicate_emergency_visit' AND a.details->'removed_visit'->>'hospital_id'=hid::text)
 );
$$;
REVOKE ALL ON FUNCTION public._retirement_unused_scope_blockers(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Integrate identity -> facility advisory -> row NOWAIT -> org-finance TRY.
-- No waiting while holding exclusive facility resources.
CREATE OR REPLACE FUNCTION public.approve_hospital_retirement_review(hid uuid,token uuid,note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); k text; verified_key text; oid uuid;
BEGIN
 IF actor IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=actor AND role='admin') THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT public._retirement_discovery_identity_key(name,address) INTO k FROM public.hospitals WHERE id=hid;
 IF NOT FOUND THEN RAISE EXCEPTION 'Unknown facility'; END IF;
 IF NOT pg_try_advisory_xact_lock(hashtextextended(k,42)) THEN RAISE EXCEPTION 'Facility identity busy; retry' USING ERRCODE='55P03'; END IF;
 IF NOT pg_try_advisory_xact_lock(hashtextextended('hospital-lifecycle:'||hid::text,0)) THEN RAISE EXCEPTION 'Facility busy; retry' USING ERRCODE='55P03'; END IF;
 SELECT public._retirement_discovery_identity_key(name,address),organization_id INTO verified_key,oid FROM public.hospitals WHERE id=hid FOR UPDATE NOWAIT;
 IF verified_key IS DISTINCT FROM k THEN RAISE EXCEPTION 'Facility identity changed; retry'; END IF;
 IF oid IS NULL OR NOT pg_try_advisory_xact_lock(hashtextextended('hospital-retirement-org-finance:'||oid::text,0)) THEN RAISE EXCEPTION 'Organization finance busy or unavailable; retry' USING ERRCODE='55P03'; END IF;
 IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id<>hid AND public._retirement_discovery_identity_key(h.name,h.address)=k)
 THEN RETURN jsonb_build_object('state','blocked','blockers',jsonb_build_object('duplicate_identity',1)); END IF;
 RETURN public._approve_unused_hospital_retirement(hid,token,note);
END $$;
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) TO authenticated;
COMMIT;
