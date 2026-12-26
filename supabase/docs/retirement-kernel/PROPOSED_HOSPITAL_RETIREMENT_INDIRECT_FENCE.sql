-- Review-only overlay, applied AFTER request-only + unused kernel in disposable native fixture.
-- Includes no production DDL authorization; public receiver grants authenticated
-- but the kernel enforces actual profile.role=admin and matches exact audit token.
BEGIN;
SET LOCAL lock_timeout='5s';
DO $$ BEGIN
 IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes'
 THEN RAISE EXCEPTION 'Disposable fixture required'; END IF;
END $$;

-- Resolve only established reference semantics, not arbitrary UUID strings.
-- Invalid metadata keys are not cast to UUID. Explicit facility IDs not
-- matching any existing facility do not become an authorization mechanism.
CREATE FUNCTION public._retirement_uuid_or_null(value text) RETURNS uuid
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT CASE WHEN value ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN value::uuid ELSE NULL END;
$$;
REVOKE ALL ON FUNCTION public._retirement_uuid_or_null(text) FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION public._retirement_scope_refs(row_doc jsonb, table_name text)
RETURNS uuid[] LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
WITH docs AS (
 SELECT row_doc AS j UNION ALL
 SELECT CASE table_name WHEN 'payments' THEN jsonb_build_object('payment_id',row_doc->>'id')
 WHEN 'visits' THEN jsonb_build_object('visit_id',row_doc->>'id')
 WHEN 'emergency_requests' THEN jsonb_build_object('request_id',row_doc->>'id') END UNION ALL
 SELECT row_doc->'metadata' UNION ALL SELECT row_doc->'provider_response'->'metadata'
 UNION ALL SELECT row_doc->'provider_response'->'data'->'object'->'metadata'
 UNION ALL SELECT row_doc->'request_snapshot'
), refs AS (
 SELECT j->>'hospital_id' hid,j->>'facility_id' fid,
 j->>'emergency_request_id' er,j->>'request_id' req,j->>'visit_id' visit,
 j->>'ambulance_id' amb,j->>'doctor_id' doc,j->>'assigned_doctor_id' assigned_doc,
 j->>'facility_claim_id' claim,j->>'payment_id' payment,
 j->>'reference_id' reference,j->>'external_reference' external
 FROM docs WHERE jsonb_typeof(j)='object'
), payments_found AS (
 SELECT p.* FROM public.payments p WHERE EXISTS(SELECT 1 FROM refs k WHERE p.id IN(public._retirement_uuid_or_null(k.payment),public._retirement_uuid_or_null(k.reference)) OR p.stripe_payment_intent_id=k.external)
), visits_found AS (
 SELECT v.* FROM public.visits v WHERE EXISTS(SELECT 1 FROM refs k WHERE v.id IN(public._retirement_uuid_or_null(k.visit),public._retirement_uuid_or_null(k.reference)))
 OR EXISTS(SELECT 1 FROM payments_found p WHERE v.id=public._retirement_uuid_or_null(p.metadata->>'visit_id') OR v.tip_payment_id=p.id)
), requests_found AS (
 SELECT e.* FROM public.emergency_requests e WHERE EXISTS(SELECT 1 FROM refs k WHERE e.id IN(public._retirement_uuid_or_null(k.er),public._retirement_uuid_or_null(k.req),public._retirement_uuid_or_null(k.reference)))
 OR e.id IN(SELECT emergency_request_id FROM payments_found)
 OR e.payment_id IN(SELECT id FROM payments_found)
 OR e.id IN(SELECT request_id FROM visits_found)
), all_ids AS (
 SELECT h.id FROM public.hospitals h WHERE EXISTS(SELECT 1 FROM refs k WHERE h.id IN(public._retirement_uuid_or_null(k.hid),public._retirement_uuid_or_null(k.fid)))
 UNION SELECT hospital_id FROM public.ambulances a WHERE EXISTS(SELECT 1 FROM refs k WHERE a.id=public._retirement_uuid_or_null(k.amb))
 OR a.id IN(SELECT ambulance_id FROM requests_found)
 UNION SELECT hospital_id FROM public.doctors d WHERE EXISTS(SELECT 1 FROM refs k WHERE d.id IN(public._retirement_uuid_or_null(k.doc),public._retirement_uuid_or_null(k.assigned_doc)))
 OR d.id IN(SELECT assigned_doctor_id FROM requests_found UNION SELECT doctor_id FROM visits_found)
 UNION SELECT facility_id FROM public.organization_facility_claims c WHERE EXISTS(SELECT 1 FROM refs k WHERE c.id=public._retirement_uuid_or_null(k.claim))
 UNION SELECT hospital_id FROM requests_found UNION SELECT hospital_id FROM visits_found
 UNION SELECT h.id FROM public.hospitals h JOIN public.emergency_status_transitions s ON h.id=public._retirement_uuid_or_null(s.request_snapshot->>'hospital_id')
 WHERE s.emergency_request_id IN(SELECT id FROM requests_found)
 UNION SELECT a.hospital_id FROM public.ambulances a JOIN public.emergency_responder_assignments x ON x.ambulance_id=a.id WHERE x.emergency_request_id IN(SELECT id FROM requests_found)
 UNION SELECT d.hospital_id FROM public.doctors d JOIN public.emergency_doctor_assignments x ON x.doctor_id=d.id WHERE x.emergency_request_id IN(SELECT id FROM requests_found)
 UNION SELECT h.id FROM public.hospitals h WHERE EXISTS(SELECT 1 FROM payments_found p WHERE h.id::text IN(p.metadata->>'hospital_id',p.metadata->>'facility_id',p.provider_response->'metadata'->>'hospital_id'))
)
SELECT COALESCE(array_agg(id ORDER BY id),ARRAY[]::uuid[]) FROM all_ids WHERE id IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public._retirement_scope_refs(jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public._retirement_indirect_fence() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE olddoc jsonb; newdoc jsonb; j jsonb; ids uuid[]:=ARRAY[]::uuid[]; resolved uuid[]; orgs uuid[]:=ARRAY[]::uuid[]; org_id uuid; h record; x uuid; scoped_orgs uuid[];
BEGIN
 IF TG_OP<>'INSERT' THEN olddoc:=to_jsonb(OLD); END IF;
 IF TG_OP<>'DELETE' THEN newdoc:=to_jsonb(NEW); END IF;
 FOREACH j IN ARRAY ARRAY[olddoc,newdoc] LOOP
  IF j IS NULL THEN CONTINUE; END IF;
  resolved:=public._retirement_scope_refs(j,TG_TABLE_NAME);
  ids:=ids||resolved;
  -- Only genuinely unassociated organization-level money is ambiguous.
  -- Canonical patient wallet top-up has NULL organization_id (not a bypass
  -- for an arbitrary org-linked row). Known Stripe payout is org-level,
  -- but we still retain historical payout as ambiguous unless exact
  -- settlement proof is separately established.
  IF TG_TABLE_NAME='payments' AND cardinality(resolved)=0 THEN
   org_id:=(j->>'organization_id')::uuid;
   IF org_id IS NOT NULL THEN orgs:=orgs||org_id; END IF;
  ELSIF TG_TABLE_NAME='wallet_ledger' AND cardinality(resolved)=0 THEN
   SELECT organization_id INTO org_id FROM public.organization_wallets WHERE id=public._retirement_uuid_or_null(j->>'wallet_id');
   IF org_id IS NOT NULL AND NOT COALESCE((
    j->>'transaction_type' IS NOT DISTINCT FROM 'payout'
    AND j->>'reference_id' IS NULL
    AND j->'metadata'->>'source' IS NOT DISTINCT FROM 'stripe-webhook'
    AND j->>'external_reference' ~ '^po_[A-Za-z0-9]+$'
    AND j->'metadata'->>'stripe_account_id' IS NOT NULL
    AND EXISTS (SELECT 1 FROM public.organizations o WHERE o.id=org_id AND o.stripe_account_id=j->'metadata'->>'stripe_account_id')
    AND j->>'idempotency_key' IS NOT DISTINCT FROM ('stripe:payout:'||(j->'metadata'->>'stripe_account_id')||':'||(j->>'external_reference'))
   ),false) THEN orgs:=orgs||org_id; END IF;
  END IF;
 END LOOP;
 -- Serialize ambiguous financial writers with approval on every current
 -- facility of their org, including previously retired rows. No full-table lock.
 SELECT COALESCE(array_agg(id),ARRAY[]::uuid[]) INTO scoped_orgs FROM public.hospitals WHERE organization_id=ANY(orgs);
 ids:=ids||scoped_orgs;
 PERFORM public._retirement_lock_hospitals(ids);
 FOR h IN SELECT id, retired_at FROM public.hospitals WHERE id=ANY(ids) ORDER BY id FOR SHARE LOOP
  IF h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Retired facility financial or clinical association denied' USING ERRCODE='42501'; END IF;
 END LOOP;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public._retirement_indirect_fence() FROM PUBLIC,anon,authenticated,service_role;
DO $$
DECLARE n text;
BEGIN
 FOREACH n IN ARRAY ARRAY['emergency_requests','visits','emergency_status_transitions','emergency_responder_assignments','ambulance_staff_assignments','emergency_doctor_assignments','doctor_schedules','insurance_billing','payments','wallet_ledger','emergency_chat_rooms','organization_verification_documents'] LOOP
  EXECUTE format('CREATE TRIGGER zzz_retirement_indirect_fence AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public._retirement_indirect_fence()',n);
 END LOOP;
END $$;

-- Expand strict gate; no historical deletion or externally inferred settlement.
ALTER FUNCTION public._retirement_unused_scope_blockers(uuid) RENAME TO _retirement_unused_scope_blockers_base;
CREATE FUNCTION public._retirement_unused_scope_blockers(hid uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT public._retirement_unused_scope_blockers_base(hid)||jsonb_build_object(
 'indirect_payment',(SELECT count(*) FROM public.payments p WHERE hid=ANY(public._retirement_scope_refs(to_jsonb(p),'payments'))),
 'indirect_ledger',(SELECT count(*) FROM public.wallet_ledger w WHERE hid=ANY(public._retirement_scope_refs(to_jsonb(w),'wallet_ledger'))),
 'unresolved_org_ledger',(SELECT count(*) FROM public.wallet_ledger w JOIN public.organization_wallets ow ON ow.id=w.wallet_id JOIN public.hospitals h ON h.organization_id=ow.organization_id
 WHERE h.id=hid AND cardinality(public._retirement_scope_refs(to_jsonb(w),'wallet_ledger'))=0),
 'indirect_insurance',(SELECT count(*) FROM public.insurance_billing x WHERE hid=ANY(public._retirement_scope_refs(to_jsonb(x),'insurance_billing'))),
 'indirect_chat',(SELECT count(*) FROM public.emergency_chat_rooms x WHERE hid=ANY(public._retirement_scope_refs(to_jsonb(x),'emergency_chat_rooms')))
 );
$$;
REVOKE ALL ON FUNCTION public._retirement_unused_scope_blockers(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Approved event created by private kernel in same transaction, then update.
-- Only authenticated RPC access; even with service_role bypassrls no invoke.
CREATE FUNCTION public.approve_hospital_retirement_review(hid uuid,token uuid,note text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT public._approve_unused_hospital_retirement(hid,token,note);
$$;
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) TO authenticated;
COMMIT;
