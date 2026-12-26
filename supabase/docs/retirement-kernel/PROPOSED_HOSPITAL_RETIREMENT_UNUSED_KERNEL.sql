-- Review-only sibling of request-only receiver. Native isolated fixture required.
-- Strict unused subset: no clinical/financial history whatsoever; no data deleted.
BEGIN;
SET LOCAL lock_timeout='5s';
DO $$ BEGIN
 IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes'
 THEN RAISE EXCEPTION 'Disposable fixture required'; END IF;
END $$;
ALTER TABLE public.hospitals ADD COLUMN IF NOT EXISTS retired_at timestamptz;

-- Shared transaction guard. The exclusive approval must never wait behind
-- a row owner that may itself be waiting for this shared advisory key.
CREATE OR REPLACE FUNCTION public._retirement_lock_hospitals(ids uuid[]) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE k bigint;
BEGIN
 IF ids IS NULL OR array_position(ids,NULL) IS NOT NULL THEN RAISE EXCEPTION 'Unresolved hospital scope'; END IF;
 FOR k IN SELECT DISTINCT hashtextextended('hospital-lifecycle:'||x::text,0) FROM unnest(ids) x ORDER BY 1 LOOP
  PERFORM pg_advisory_xact_lock_shared(k);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public._retirement_lock_hospitals(uuid[]) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public._retirement_unused_scope_blockers(hid uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
WITH a AS (SELECT id FROM public.ambulances WHERE hospital_id=hid),
 d AS (SELECT id FROM public.doctors WHERE hospital_id=hid),
 r AS (SELECT e.id,e.payment_id FROM public.emergency_requests e
       WHERE e.hospital_id=hid OR e.ambulance_id IN (SELECT id FROM a)
       OR e.assigned_doctor_id IN (SELECT id FROM d)
       OR EXISTS(SELECT 1 FROM public.emergency_responder_assignments s WHERE s.emergency_request_id=e.id AND s.ambulance_id IN (SELECT id FROM a))
       OR EXISTS(SELECT 1 FROM public.emergency_doctor_assignments s WHERE s.emergency_request_id=e.id AND s.doctor_id IN (SELECT id FROM d))
       OR EXISTS(SELECT 1 FROM public.emergency_status_transitions s WHERE s.emergency_request_id=e.id AND s.request_snapshot->>'hospital_id'=hid::text)),
 v AS (SELECT id,tip_payment_id FROM public.visits WHERE hospital_id=hid OR doctor_id IN (SELECT id FROM d) OR request_id IN (SELECT id FROM r)),
 p AS (SELECT id,stripe_payment_intent_id FROM public.payments WHERE emergency_request_id IN (SELECT id FROM r) OR id IN (SELECT payment_id FROM r)
       OR id IN (SELECT tip_payment_id FROM v) OR metadata->>'hospital_id'=hid::text
       OR metadata->>'facility_id'=hid::text OR metadata->>'visit_id' IN (SELECT id::text FROM v)),
 h AS (SELECT * FROM public.hospitals WHERE id=hid)
SELECT jsonb_build_object(
 'clinical_requests',(SELECT count(*) FROM r),
 'clinical_transitions',(SELECT count(*) FROM public.emergency_status_transitions WHERE request_snapshot->>'hospital_id'=hid::text),
 'visits',(SELECT count(*) FROM v),
 'fleet',(SELECT count(*) FROM a),'doctors',(SELECT count(*) FROM d),
 'payments',(SELECT count(*) FROM p),
 'insurance',(SELECT count(*) FROM public.insurance_billing WHERE hospital_id=hid OR emergency_request_id IN (SELECT id FROM r)),
 'ledger',(SELECT count(*) FROM public.wallet_ledger WHERE reference_id IN (SELECT id FROM p UNION SELECT id FROM r UNION SELECT id FROM v) OR external_reference IN (SELECT stripe_payment_intent_id FROM p) OR metadata->>'hospital_id'=hid::text OR metadata->>'facility_id'=hid::text),
 -- Unlinked org money cannot be proved unrelated: conservative block even if status=completed.
 'ambiguous_org_payment',(SELECT count(*) FROM public.payments x WHERE x.organization_id=(SELECT organization_id FROM h)
   AND x.emergency_request_id IS NULL
   AND NOT EXISTS(SELECT 1 FROM public.visits y WHERE y.id::text=x.metadata->>'visit_id' OR y.tip_payment_id=x.id)
   AND NOT (x.metadata->>'is_top_up' IS NOT DISTINCT FROM 'true' AND x.metadata->>'payment_kind' IS NOT DISTINCT FROM 'top_up')),
 'unresolved_claim',(SELECT count(*) FROM public.organization_facility_claims WHERE facility_id=hid AND (status IS NULL OR status NOT IN ('approved','rejected','withdrawn'))),
 -- Only known zero inventory allowed by this subset. Never reset inventory to manufacture proof.
 'unknown_or_nonzero_capacity',(SELECT count(*) FROM h WHERE total_beds IS DISTINCT FROM 0 OR available_beds IS DISTINCT FROM 0 OR icu_beds_available IS DISTINCT FROM 0
   OR bed_availability IS DISTINCT FROM '{}'::jsonb OR ambulances_count IS DISTINCT FROM 0 OR ambulance_availability IS DISTINCT FROM '{}'::jsonb)
);
$$;
REVOKE ALL ON FUNCTION public._retirement_unused_scope_blockers(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Direct affiliation writers cannot attach to a retired marker; AFTER trigger
-- observes final row after all normalizers. FOR SHARE ensures even an old RR
-- transaction cannot inspect a stale marker after waiting for approval.
CREATE FUNCTION public._retirement_fence_direct_affiliation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE before_id uuid; after_id uuid; ids uuid[]; h record;
BEGIN
 IF TG_OP<>'INSERT' THEN before_id:=(to_jsonb(OLD)->>TG_ARGV[0])::uuid; END IF;
 IF TG_OP<>'DELETE' THEN after_id:=(to_jsonb(NEW)->>TG_ARGV[0])::uuid; END IF;
 ids:=array_remove(ARRAY[before_id,after_id],NULL);
 PERFORM public._retirement_lock_hospitals(ids);
 FOR h IN SELECT retired_at FROM public.hospitals WHERE id=ANY(ids) ORDER BY id FOR SHARE LOOP
  IF h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Retired facility is immutable' USING ERRCODE='42501'; END IF;
 END LOOP;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public._retirement_fence_direct_affiliation() FROM PUBLIC,anon,authenticated,service_role;
DO $$
DECLARE item text[];
BEGIN
 FOREACH item SLICE 1 IN ARRAY ARRAY[
 ARRAY['ambulances','hospital_id'],ARRAY['doctors','hospital_id'],ARRAY['emergency_requests','hospital_id'],
 ARRAY['visits','hospital_id'],ARRAY['insurance_billing','hospital_id'],ARRAY['providers','hospital_id'],
 ARRAY['hospital_media','hospital_id'],ARRAY['service_pricing','hospital_id'],ARRAY['room_pricing','hospital_id'],
 ARRAY['organization_facility_claims','facility_id'],ARRAY['organization_verification_documents','facility_id']]
 LOOP
 EXECUTE format('CREATE TRIGGER zz_retirement_fence AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public._retirement_fence_direct_affiliation(%L)',item[1],item[2]);
 END LOOP;
END $$;

-- Base request-only audit namespace is extended only in the combined review
-- generator. No direct marker write, including by service_role.
CREATE FUNCTION public._retirement_guard_hospital_marker() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE owner_name name;
BEGIN
 IF TG_OP='INSERT' THEN
  IF NEW.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Cannot create retired facility'; END IF;
  RETURN NEW;
 END IF;
 IF OLD.retired_at IS NOT NULL THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'Retired facility history is immutable' USING ERRCODE='42501'; END IF;
  IF to_jsonb(NEW) IS DISTINCT FROM to_jsonb(OLD) THEN RAISE EXCEPTION 'Retired facility is immutable' USING ERRCODE='42501'; END IF;
  RETURN NEW;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 IF NEW.retired_at IS NOT NULL THEN
  SELECT pg_get_userbyid(relowner) INTO owner_name FROM pg_class WHERE oid=TG_RELID;
  IF current_user IS DISTINCT FROM owner_name OR NOT EXISTS(
   SELECT 1 FROM public.admin_audit_log WHERE action='hospital_retirement_review_approved' AND details->>'hospital_id'=OLD.id::text AND admin_id=auth.uid())
  THEN RAISE EXCEPTION 'Retirement authority required' USING ERRCODE='42501'; END IF;
  IF NEW.status IS DISTINCT FROM 'offline' OR NEW.dispatch_eligible OR NEW.emergency_eligible OR NEW.booking_eligible THEN
   RAISE EXCEPTION 'Retirement must fence all eligibility';
  END IF;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER zzz_retirement_guard_hospital_marker BEFORE INSERT OR UPDATE OR DELETE ON public.hospitals FOR EACH ROW EXECUTE FUNCTION public._retirement_guard_hospital_marker();
REVOKE ALL ON FUNCTION public._retirement_guard_hospital_marker() FROM PUBLIC,anon,authenticated,service_role;

-- Deliberately private until all indirect/metadata writer fences, actual
-- callback/discovery verification and exact deployed catalog parity pass.
CREATE FUNCTION public._approve_unused_hospital_retirement(hid uuid, token uuid, note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); h public.hospitals%ROWTYPE; p public.profiles%ROWTYPE; r public.admin_audit_log%ROWTYPE; b jsonb; prior text;
BEGIN
 IF actor IS NULL OR hid IS NULL OR token IS NULL OR note IS NULL OR length(btrim(note)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Invalid retirement'; END IF;
 IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'Retirement requires fresh read committed transaction'; END IF;
 IF NOT pg_try_advisory_xact_lock(hashtextextended('hospital-lifecycle:'||hid::text,0)) THEN RAISE EXCEPTION 'Facility busy; retry' USING ERRCODE='55P03'; END IF;
 SELECT * INTO p FROM public.profiles WHERE id=actor FOR SHARE NOWAIT;
 IF NOT FOUND OR p.role IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT * INTO r FROM public.admin_audit_log WHERE action='hospital_retirement_review_requested' AND details->>'hospital_id'=hid::text AND details->>'request_id'=token::text;
 IF NOT FOUND THEN RAISE EXCEPTION 'Stale request'; END IF;
 SELECT * INTO h FROM public.hospitals WHERE id=hid FOR UPDATE NOWAIT;
 IF NOT FOUND OR h.organization_id::text IS DISTINCT FROM r.details->>'organization_id' THEN RAISE EXCEPTION 'Ownership changed'; END IF;
 PERFORM 1 FROM public.organizations WHERE id=h.organization_id AND is_active IS TRUE AND verification_status='verified' FOR SHARE NOWAIT;
 IF NOT FOUND THEN RAISE EXCEPTION 'Organization unavailable'; END IF;
 SELECT action INTO prior FROM public.admin_audit_log WHERE action IN ('hospital_retirement_review_approved','hospital_retirement_review_declined','hospital_retirement_review_withdrawn') AND details->>'request_id'=token::text;
 IF prior='hospital_retirement_review_approved' AND h.retired_at IS NOT NULL THEN RETURN jsonb_build_object('state','retired','idempotent',true,'request_id',token); END IF;
 IF prior IS NOT NULL OR h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Already resolved'; END IF;
 b:=public._retirement_unused_scope_blockers(hid);
 IF EXISTS(SELECT 1 FROM jsonb_each(b) x WHERE x.value::text::numeric>0) THEN RETURN jsonb_build_object('state','blocked','blockers',b); END IF;
 INSERT INTO public.admin_audit_log(admin_id,action,details) VALUES(actor,'hospital_retirement_review_approved',r.details||jsonb_build_object('resolution_reason',btrim(note)));
 UPDATE public.hospitals SET retired_at=clock_timestamp(),status='offline',dispatch_eligible=false,emergency_eligible=false,booking_eligible=false WHERE id=hid;
 RETURN jsonb_build_object('state','retired','request_id',token);
END $$;
REVOKE ALL ON FUNCTION public._approve_unused_hospital_retirement(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
COMMIT;
