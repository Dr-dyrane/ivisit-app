-- ROOT OPERATOR ONLY. FORCED ROLLBACK ONLY; reviewed joint candidate.
-- Explicit linked project verification, no parallel schema operations; abort on any failure.
DO $outer$
BEGIN
 PERFORM set_config('ivisit.create_fixture_run','c672f325-5f88-4d84-91e6-7aedb0526ac2',true);
 PERFORM set_config('lock_timeout','3000',true);
 PERFORM set_config('statement_timeout','25000',true);
 BEGIN
 EXECUTE $candidate$-- JOINT HOSPITAL CREATE + UNUSED RETIREMENT CANDIDATE. NOT INSTALLED.
-- Root must review and execute one transaction only after joint native/linked rollback
-- overlay and exact linked rollback pass. No fixture-only GUC needed on live.
DO $catalog$
BEGIN
 IF current_user IS DISTINCT FROM 'postgres' OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.hospitals'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR md5(pg_get_functiondef('public.review_console_facility_claim(uuid,text,text)'::regprocedure))<>'0dbc5b0677d53b0110bd9fae3cd4e9df'
 OR md5(pg_get_functiondef('public.delete_hospital_by_admin(uuid)'::regprocedure))<>'d39bb9026c50cae34133046ae4cea571'
 OR to_regprocedure('public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)') IS NOT NULL
 OR to_regprocedure('public.search_additional_hospital_candidates(uuid,text)') IS NOT NULL
 OR to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NOT NULL
 OR to_regprocedure('public._retirement_lock_hospitals(uuid[])') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='hospitals' AND column_name IN ('retired_at','management_activation_pending'))
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='organization_facility_claims' AND column_name='additional_facility_claim')
 THEN RAISE EXCEPTION 'HOSPITAL_JOINT_CATALOG_CHANGED'; END IF;
END $catalog$;


-- Isolated request-only proposal, alternative to the broader lifecycle draft.
-- No new table/column or hospital mutation. Existing private audit log is the
-- immutable intent ledger; ordinary clinical workflows unaffected.
-- Do not deploy independently until canonical grants and Console journey verified.
DO $gate$
DECLARE audit_owner name; old_delete oid;
BEGIN
 SELECT pg_get_userbyid(relowner) INTO STRICT audit_owner
 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity;
 IF current_user IS DISTINCT FROM audit_owner THEN
   RAISE EXCEPTION 'Retirement receiver owner must own admin audit table';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.hospitals'::regclass AND relrowsecurity) THEN
   RAISE EXCEPTION 'Hospital RLS must be enabled';
 END IF;
 old_delete:=to_regprocedure('public.delete_hospital_by_admin(uuid)');
 IF old_delete IS NULL OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=old_delete AND prorettype='jsonb'::regtype AND prosecdef) THEN
   RAISE EXCEPTION 'Legacy delete receiver changed; exact catalog review required';
 END IF;
 IF to_regprocedure('public.request_hospital_retirement_review(uuid,uuid,uuid,text)') IS NOT NULL
    OR to_regprocedure('public.resolve_hospital_retirement_review(uuid,uuid,text,text)') IS NOT NULL
    OR to_regprocedure('public.list_hospital_retirement_reviews()') IS NOT NULL
    OR to_regprocedure('public.review_hospital_retirement(uuid,uuid,text,text)') IS NOT NULL
    OR EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.hospitals'::regclass AND attname='retired_at' AND NOT attisdropped) THEN
   RAISE EXCEPTION 'Existing retirement authorities require reconciliation';
 END IF;
END
$gate$;
CREATE FUNCTION public._retirement_review_lock_hospitals(ids uuid[]) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE k bigint;
BEGIN
 IF ids IS NULL OR array_position(ids,NULL) IS NOT NULL THEN
   RAISE EXCEPTION 'Unresolved lifecycle lock scope'; END IF;
 FOR k IN SELECT DISTINCT hashtextextended('hospital-lifecycle:'||x::text,0)
          FROM unnest(ids) x ORDER BY 1 LOOP
   PERFORM pg_advisory_xact_lock(k);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public._retirement_review_lock_hospitals(uuid[]) FROM PUBLIC,anon,authenticated,service_role;

-- Only stable counts/codes. Each related request comes through a target,
-- station ambulance, doctor, or historic responder assignment.
-- Existing clinical statuses are canonical; absence of settlement proof
-- remains a blocker even if all visible records appear terminal.
CREATE FUNCTION public._retirement_review_known_blockers(hid uuid) RETURNS jsonb
 LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 WITH a AS (SELECT id FROM public.ambulances WHERE hospital_id=hid),
 d AS (SELECT id FROM public.doctors WHERE hospital_id=hid),
 r AS (
   SELECT e.id,e.status,e.payment_status,e.card_bed_hold_intent_id,e.payment_id
   FROM public.emergency_requests e
   WHERE e.hospital_id=hid OR e.ambulance_id IN (SELECT id FROM a)
     OR e.assigned_doctor_id IN (SELECT id FROM d)
     OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments s
          WHERE s.emergency_request_id=e.id AND s.ambulance_id IN (SELECT id FROM a))
     OR EXISTS (SELECT 1 FROM public.emergency_doctor_assignments da
          WHERE da.emergency_request_id=e.id AND da.doctor_id IN (SELECT id FROM d))
 ), v AS (
   SELECT id,status,lifecycle_state,tip_payment_id FROM public.visits
   WHERE hospital_id=hid OR doctor_id IN (SELECT id FROM d)
      OR request_id IN (SELECT id FROM r)
 )
 SELECT jsonb_build_object(
 'open_requests',(SELECT count(*) FROM r WHERE status IS NULL OR status NOT IN ('completed','cancelled')),
 'uncleared_card_holds',(SELECT count(*) FROM r WHERE card_bed_hold_intent_id IS NOT NULL),
 'unsettled_request_payment',(SELECT count(*) FROM r WHERE payment_status IS NULL OR payment_status NOT IN ('paid','completed','refunded','failed','declined')),
 'open_visits',(SELECT count(*) FROM v WHERE status IS NULL OR status NOT IN ('completed','cancelled')),
 'active_dispatch_assignments',(SELECT count(*) FROM public.emergency_responder_assignments s WHERE
   (s.emergency_request_id IN (SELECT id FROM r) OR s.ambulance_id IN (SELECT id FROM a))
   AND (s.status IS NULL OR s.status NOT IN ('declined','released','completed','cancelled'))),
 -- Any current affiliation needs explicit safe reassignment, not auto-detach.
 'fleet_affiliations',(SELECT count(*) FROM a),
 'active_fleet_staff',(SELECT count(*) FROM public.ambulance_staff_assignments sa
    WHERE (sa.ambulance_id IN (SELECT id FROM a) OR sa.ambulance_id IN
      (SELECT ambulance_id FROM public.emergency_responder_assignments s WHERE s.emergency_request_id IN (SELECT id FROM r)))
     AND (sa.status IS NULL OR sa.status NOT IN ('ended','cancelled'))),
 'active_doctor_assignments',(SELECT count(*) FROM public.emergency_doctor_assignments da
    WHERE (da.doctor_id IN (SELECT id FROM d) OR da.emergency_request_id IN (SELECT id FROM r))
      AND (da.status IS NULL OR da.status NOT IN ('completed','cancelled'))),
 'doctor_affiliations',(SELECT count(*) FROM d),
 'unresolved_claims',(SELECT count(*) FROM public.organization_facility_claims c WHERE c.facility_id=hid
   AND (c.status IS NULL OR c.status NOT IN ('approved','rejected','withdrawn'))),
 'unsettled_linked_payments',(SELECT count(*) FROM public.payments p
    WHERE (p.emergency_request_id IN (SELECT id FROM r)
        OR p.id IN (SELECT payment_id FROM r)
        OR p.id IN (SELECT tip_payment_id FROM v))
      AND (p.status IS NULL OR p.status NOT IN ('completed','refunded','failed','declined'))),
 'unsettled_insurance',(SELECT count(*) FROM public.insurance_billing i
    WHERE (i.hospital_id=hid OR i.emergency_request_id IN (SELECT id FROM r))
      AND (i.status IS NULL OR i.status NOT IN ('paid','rejected'))),
 -- NOT a claim of settlement, zero occupancy, closure or completeness.
 'additional_proof_required',true
 );
$$;
REVOKE ALL ON FUNCTION public._retirement_review_known_blockers(uuid) FROM PUBLIC,anon,authenticated,service_role;


CREATE UNIQUE INDEX hospital_retirement_review_request_token_idx ON public.admin_audit_log ((details->>'request_id')) WHERE action='hospital_retirement_review_requested';
CREATE UNIQUE INDEX hospital_retirement_review_resolution_token_idx ON public.admin_audit_log ((details->>'request_id')) WHERE action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved');
CREATE INDEX hospital_retirement_review_hospital_idx ON public.admin_audit_log ((details->>'hospital_id')) WHERE action='hospital_retirement_review_requested';
REVOKE INSERT,UPDATE,DELETE ON public.admin_audit_log FROM PUBLIC,anon,authenticated;
REVOKE TRUNCATE ON public.admin_audit_log FROM PUBLIC,anon,authenticated,service_role;
REVOKE DELETE,TRUNCATE ON public.hospitals FROM PUBLIC,anon,authenticated;
REVOKE TRUNCATE ON public.hospitals FROM service_role;

-- Reserved namespace is immutable even if a future ordinary direct audit
-- grant appears. Table owner is the SECURITY DEFINER receiver authority; a
-- privileged DDL administrator remains outside this application threat model.
CREATE FUNCTION public.guard_retirement_review_audit_events() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE reserved_new boolean:=false; reserved_old boolean:=false; table_owner name;
BEGIN
 IF TG_OP<>'DELETE' THEN reserved_new:=left(NEW.action,length('hospital_retirement_review_'))='hospital_retirement_review_'; END IF;
 IF TG_OP<>'INSERT' THEN reserved_old:=left(OLD.action,length('hospital_retirement_review_'))='hospital_retirement_review_'; END IF;
 IF reserved_new OR reserved_old THEN
   IF TG_OP<>'INSERT' THEN RAISE EXCEPTION 'Retirement review event is immutable' USING ERRCODE='42501'; END IF;
   SELECT pg_get_userbyid(relowner) INTO table_owner FROM pg_class WHERE oid=TG_RELID;
   IF current_user IS DISTINCT FROM table_owner OR NEW.action NOT IN ('hospital_retirement_review_requested','hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved') THEN RAISE EXCEPTION 'Reserved retirement event' USING ERRCODE='42501'; END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;
CREATE TRIGGER guard_retirement_review_audit_events BEFORE INSERT OR UPDATE OR DELETE ON public.admin_audit_log FOR EACH ROW EXECUTE FUNCTION public.guard_retirement_review_audit_events();
REVOKE ALL ON FUNCTION public.guard_retirement_review_audit_events() FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.request_hospital_retirement_review(hid uuid, expected_org uuid, token uuid, note text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); p public.profiles%ROWTYPE; h public.hospitals%ROWTYPE; b jsonb; prior public.admin_audit_log%ROWTYPE; outcome text;
BEGIN
 IF actor IS NULL OR hid IS NULL OR expected_org IS NULL OR token IS NULL OR note IS NULL OR length(btrim(note)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Invalid request' USING ERRCODE='22023'; END IF;
 PERFORM public._retirement_review_lock_hospitals(ARRAY[hid]);
 SELECT * INTO p FROM public.profiles WHERE id=actor FOR SHARE;
 IF NOT FOUND OR p.role IS DISTINCT FROM 'org_admin' OR p.organization_id IS DISTINCT FROM expected_org THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 PERFORM 1 FROM public.organizations WHERE id=expected_org AND is_active IS TRUE AND verification_status='verified' FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT * INTO h FROM public.hospitals WHERE id=hid FOR SHARE;
 IF NOT FOUND OR h.organization_id IS DISTINCT FROM expected_org THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT * INTO prior FROM public.admin_audit_log WHERE action='hospital_retirement_review_requested' AND details->>'request_id'=token::text;
 IF FOUND THEN
   IF prior.admin_id IS DISTINCT FROM actor OR prior.details->>'hospital_id' IS DISTINCT FROM hid::text OR prior.details->>'organization_id' IS DISTINCT FROM expected_org::text OR prior.details->>'reason' IS DISTINCT FROM btrim(note) THEN RAISE EXCEPTION 'Stale or conflicting request' USING ERRCODE='22023'; END IF;
   SELECT CASE WHEN action='hospital_retirement_review_approved' THEN 'retired' WHEN action='hospital_retirement_review_declined' THEN 'declined' ELSE 'withdrawn' END INTO outcome FROM public.admin_audit_log WHERE action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved') AND details->>'request_id'=token::text;
   RETURN jsonb_build_object('state',COALESCE(outcome,'pending'),'request_id',token,'approval_available',false,'idempotent',true);
 END IF;
 IF h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'Already retired' USING ERRCODE='22023'; END IF;
 IF EXISTS(SELECT 1 FROM public.admin_audit_log r WHERE r.action='hospital_retirement_review_requested' AND r.details->>'hospital_id'=hid::text AND NOT EXISTS(SELECT 1 FROM public.admin_audit_log z WHERE z.action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved') AND z.details->>'request_id'=r.details->>'request_id')) THEN RAISE EXCEPTION 'Existing pending request'; END IF;
 b:=public._retirement_review_known_blockers(hid);
 IF EXISTS(SELECT 1 FROM jsonb_each(b) kv WHERE CASE WHEN jsonb_typeof(kv.value)='number' THEN kv.value::text::numeric>0 ELSE false END) THEN RETURN jsonb_build_object('state','blocked','blockers',b,'approval_available',false); END IF;
 INSERT INTO public.admin_audit_log(admin_id,action,details) VALUES(actor,'hospital_retirement_review_requested',jsonb_build_object('hospital_id',hid,'organization_id',expected_org,'request_id',token,'reason',btrim(note)));
 RETURN jsonb_build_object('state','pending','request_id',token,'approval_available',false);
END $$;
REVOKE ALL ON FUNCTION public.request_hospital_retirement_review(uuid,uuid,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.request_hospital_retirement_review(uuid,uuid,uuid,text) TO authenticated;

CREATE FUNCTION public.resolve_hospital_retirement_review(hid uuid, token uuid, decision text, note text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); p public.profiles%ROWTYPE; r public.admin_audit_log%ROWTYPE; h public.hospitals%ROWTYPE; previous text; event_action text;
BEGIN
 IF actor IS NULL OR hid IS NULL OR token IS NULL OR decision IS NULL OR decision NOT IN ('withdraw','decline') OR note IS NULL OR length(btrim(note)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Invalid or unavailable review decision' USING ERRCODE='22023'; END IF;
 PERFORM public._retirement_review_lock_hospitals(ARRAY[hid]);
 SELECT * INTO p FROM public.profiles WHERE id=actor FOR SHARE;
 IF NOT FOUND OR (decision='decline' AND p.role IS DISTINCT FROM 'admin') OR (decision='withdraw' AND p.role IS DISTINCT FROM 'org_admin') THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT * INTO r FROM public.admin_audit_log WHERE action='hospital_retirement_review_requested' AND details->>'hospital_id'=hid::text AND details->>'request_id'=token::text;
 IF NOT FOUND THEN RAISE EXCEPTION 'Stale request' USING ERRCODE='22023'; END IF;
 SELECT * INTO h FROM public.hospitals WHERE id=hid FOR SHARE;
 IF decision='withdraw' AND (h.organization_id IS DISTINCT FROM p.organization_id OR r.details->>'organization_id' IS DISTINCT FROM p.organization_id::text OR NOT EXISTS(SELECT 1 FROM public.organizations WHERE id=p.organization_id AND is_active IS TRUE AND verification_status='verified')) THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 event_action:=CASE WHEN decision='decline' THEN 'hospital_retirement_review_declined' ELSE 'hospital_retirement_review_withdrawn' END;
 SELECT action INTO previous FROM public.admin_audit_log WHERE action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved') AND details->>'request_id'=token::text;
 IF FOUND THEN
   IF previous IS DISTINCT FROM event_action THEN RAISE EXCEPTION 'Already resolved' USING ERRCODE='22023'; END IF;
   RETURN jsonb_build_object('state',CASE WHEN decision='decline' THEN 'declined' ELSE 'withdrawn' END,'request_id',token,'idempotent',true);
 END IF;
 INSERT INTO public.admin_audit_log(admin_id,action,details) VALUES(actor,event_action,r.details||jsonb_build_object('resolution_reason',btrim(note)));
 RETURN jsonb_build_object('state',CASE WHEN decision='decline' THEN 'declined' ELSE 'withdrawn' END,'request_id',token);
END $$;
REVOKE ALL ON FUNCTION public.resolve_hospital_retirement_review(uuid,uuid,text,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.resolve_hospital_retirement_review(uuid,uuid,text,text) TO authenticated;

CREATE FUNCTION public.list_hospital_retirement_reviews()
 RETURNS TABLE(approval_type text,request_id uuid,hospital_id uuid,facility_name text,organization_id uuid,requested_at timestamptz,reason text,approval_available boolean,ownership_changed boolean)
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); p public.profiles%ROWTYPE;
BEGIN
 SELECT * INTO p FROM public.profiles WHERE id=actor;
 IF actor IS NULL OR NOT FOUND OR COALESCE(p.role,'') NOT IN ('admin','org_admin') THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 IF p.role='org_admin' AND NOT EXISTS(SELECT 1 FROM public.organizations WHERE id=p.organization_id AND is_active IS TRUE AND verification_status='verified') THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 RETURN QUERY SELECT 'hospital_retirement'::text,(r.details->>'request_id')::uuid,(r.details->>'hospital_id')::uuid,h.name,(r.details->>'organization_id')::uuid,r.created_at,r.details->>'reason',
 COALESCE(p.role='admin' AND h.organization_id=(r.details->>'organization_id')::uuid AND h.retired_at IS NULL
  AND EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=h.organization_id AND o.is_active IS TRUE AND o.verification_status='verified'),false),
 h.organization_id IS DISTINCT FROM (r.details->>'organization_id')::uuid
 FROM public.admin_audit_log r LEFT JOIN public.hospitals h ON h.id::text=r.details->>'hospital_id'
 WHERE r.action='hospital_retirement_review_requested' AND NOT EXISTS(SELECT 1 FROM public.admin_audit_log z WHERE z.action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn','hospital_retirement_review_approved') AND z.details->>'request_id'=r.details->>'request_id')
 AND (p.role='admin' OR (h.organization_id=p.organization_id AND r.details->>'organization_id'=p.organization_id::text))
 ORDER BY r.created_at,r.id;
END $$;
REVOKE ALL ON FUNCTION public.list_hospital_retirement_reviews() FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.list_hospital_retirement_reviews() TO authenticated;

-- Disable the historic destructive receiver; no new retire or hard-delete RPC.
CREATE OR REPLACE FUNCTION public.delete_hospital_by_admin(target_hospital_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'Hospital hard deletion disabled' USING ERRCODE='42501'; END $$;
REVOKE ALL ON FUNCTION public.delete_hospital_by_admin(uuid) FROM PUBLIC,anon,authenticated,service_role;


-- Defense against an inherited table grant, owner changes, or broad default
-- EXECUTE grants. No private clinical writer or final approval is installed.
DO $gate$
DECLARE n text; r text;
BEGIN
 FOREACH n IN ARRAY ARRAY['request_hospital_retirement_review(uuid,uuid,uuid,text)',
    'resolve_hospital_retirement_review(uuid,uuid,text,text)','list_hospital_retirement_reviews()'] LOOP
   IF NOT has_function_privilege('authenticated','public.'||n,'EXECUTE')
      OR has_function_privilege('anon','public.'||n,'EXECUTE')
      OR has_function_privilege('service_role','public.'||n,'EXECUTE') THEN
     RAISE EXCEPTION 'Retirement review receiver grant mismatch: %',n;
   END IF;
 END LOOP;
 FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
   IF has_function_privilege(r,'public.delete_hospital_by_admin(uuid)','EXECUTE')
      OR has_table_privilege(r,'public.admin_audit_log','TRUNCATE')
      OR has_table_privilege(r,'public.hospitals','TRUNCATE') THEN
     RAISE EXCEPTION 'Destructive privileges still exposed: %',r;
   END IF;
 END LOOP;
 IF has_table_privilege('authenticated','public.hospitals','DELETE')
    OR has_table_privilege('anon','public.hospitals','DELETE') THEN
   RAISE EXCEPTION 'Client direct Hospital DELETE remains exposed';
 END IF;
END
$gate$;

-- Review-only sibling of request-only receiver. Native isolated fixture required.
-- Strict unused subset: no clinical/financial history whatsoever; no data deleted.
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

-- Review-only overlay, applied AFTER request-only + unused kernel in disposable native fixture.
-- Includes no production DDL authorization; public receiver grants authenticated
-- but the kernel enforces actual profile.role=admin and matches exact audit token.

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

-- Follow-up: canonical source org_structure normalize_hospital_bed_state
-- always materializes four zero keys for a new unused hospital. Do not
-- manufacture emptiness by resetting inventory: recognize exact existing zero
-- representation in the blocker. Apply after indirect fence, before discovery.
ALTER FUNCTION public._retirement_unused_scope_blockers(uuid) RENAME TO _retirement_unused_scope_blockers_indirect;
CREATE FUNCTION public._retirement_unused_scope_blockers(hid uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT public._retirement_unused_scope_blockers_indirect(hid)||jsonb_build_object(
 'unknown_or_nonzero_capacity',(SELECT count(*) FROM public.hospitals h WHERE id=hid AND
 (h.provider_type IS DISTINCT FROM 'hospital' OR total_beds IS DISTINCT FROM 0 OR available_beds IS DISTINCT FROM 0 OR icu_beds_available IS DISTINCT FROM 0
  OR bed_availability IS NULL OR bed_availability NOT IN ('{}'::jsonb,'{"available":0,"icu":0,"standard":0,"total":0}'::jsonb)
  OR ambulances_count IS DISTINCT FROM 0 OR ambulance_availability IS DISTINCT FROM '{}'::jsonb))
 );
$$;
REVOKE ALL ON FUNCTION public._retirement_unused_scope_blockers(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Review-only overlay. Apply only after marker exists in disposable fixture.
CREATE FUNCTION public._retirement_discovery_text(value text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT lower(regexp_replace(btrim(COALESCE(value,'')),'[[:space:]]+',' ','g'));
$$;
REVOKE ALL ON FUNCTION public._retirement_discovery_text(text) FROM PUBLIC,anon,authenticated,service_role;

-- Canonical donor: PROPOSED_HOSPITAL_CREATE_CONTRACT.sql
-- managed_facility_identity_key() uses lower + whitespace fold + chr(31).
-- Share exact seed=42 lock; never an independent identity namespace.
CREATE FUNCTION public._retirement_discovery_identity_key(n text,a text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT public._retirement_discovery_text(n)||chr(31)||public._retirement_discovery_text(a);
$$;
REVOKE ALL ON FUNCTION public._retirement_discovery_identity_key(text,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public._retirement_guard_discovery_identity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE k text:=public._retirement_discovery_identity_key(NEW.name,NEW.address);
BEGIN
 IF TG_OP='UPDATE' AND k=public._retirement_discovery_identity_key(OLD.name,OLD.address) AND NEW.place_id IS NOT DISTINCT FROM OLD.place_id THEN RETURN NEW; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(k,42));
 IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id IS DISTINCT FROM NEW.id AND h.retired_at IS NOT NULL AND
  (public._retirement_discovery_identity_key(h.name,h.address)=k OR (NEW.place_id IS NOT NULL AND NEW.place_id=h.place_id)))
 THEN RAISE EXCEPTION 'Retired facility identity cannot be rediscovered' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER yy_retirement_guard_discovery_identity BEFORE INSERT OR UPDATE OF name,address,place_id ON public.hospitals FOR EACH ROW EXECUTE FUNCTION public._retirement_guard_discovery_identity();
REVOKE ALL ON FUNCTION public._retirement_guard_discovery_identity() FROM PUBLIC,anon,authenticated,service_role;

-- Raw provider persistence and approval serialize against identical identity.
-- Approval must not retire if another canonical UUID already has that identity.
CREATE OR REPLACE FUNCTION public.approve_hospital_retirement_review(hid uuid,token uuid,note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); k text; verified_key text;
BEGIN
 IF actor IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=actor AND role='admin') THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT public._retirement_discovery_identity_key(name,address) INTO k FROM public.hospitals WHERE id=hid;
 IF NOT FOUND THEN RAISE EXCEPTION 'Unknown facility'; END IF;
 IF NOT pg_try_advisory_xact_lock(hashtextextended(k,42)) THEN RAISE EXCEPTION 'Facility identity busy; retry' USING ERRCODE='55P03'; END IF;
 -- Acquire facility exclusive before touching its row, as private kernel does.
 IF NOT pg_try_advisory_xact_lock(hashtextextended('hospital-lifecycle:'||hid::text,0)) THEN RAISE EXCEPTION 'Facility busy; retry' USING ERRCODE='55P03'; END IF;
 SELECT public._retirement_discovery_identity_key(name,address) INTO verified_key FROM public.hospitals WHERE id=hid FOR UPDATE NOWAIT;
 IF verified_key IS DISTINCT FROM k THEN RAISE EXCEPTION 'Facility identity changed; retry'; END IF;
 IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id<>hid AND public._retirement_discovery_identity_key(h.name,h.address)=k)
 THEN RETURN jsonb_build_object('state','blocked','blockers',jsonb_build_object('duplicate_identity',1)); END IF;
 RETURN public._approve_unused_hospital_retirement(hid,token,note);
END $$;
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) TO authenticated;

-- Privileged Edge only. Receives bounded candidate identities; returns ordinal
-- matches only, no hospital records or private reasons. No RLS changes for
-- historical direct getById hydration.
CREATE FUNCTION public.retired_provider_discovery_ordinals(candidates jsonb)
RETURNS integer[] LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE result integer[];
BEGIN
 IF jsonb_typeof(candidates) IS DISTINCT FROM 'array' OR jsonb_array_length(candidates)>250 THEN RAISE EXCEPTION 'Invalid discovery batch'; END IF;
 SELECT COALESCE(array_agg(i::integer ORDER BY i),ARRAY[]::integer[]) INTO result
 FROM jsonb_array_elements(candidates) WITH ORDINALITY AS c(j,i)
 WHERE EXISTS(
 SELECT 1 FROM public.hospitals h WHERE h.retired_at IS NOT NULL AND (
 h.id=public._retirement_uuid_or_null(c.j->>'id') OR
 (NULLIF(btrim(c.j->>'place_id'),'') IS NOT NULL AND h.place_id=btrim(c.j->>'place_id')) OR
 (public._retirement_discovery_text(c.j->>'name')<>'' AND public._retirement_discovery_text(c.j->>'address')<>''
  AND public._retirement_discovery_text(h.name)=public._retirement_discovery_text(c.j->>'name')
  AND public._retirement_discovery_text(h.address)=public._retirement_discovery_text(c.j->>'address'))
 ));
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.retired_provider_discovery_ordinals(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.retired_provider_discovery_ordinals(jsonb) TO service_role;

-- Additive review-only overlay AFTER normalized discovery fence. Keep legitimate
-- organization-wide money independent of any one retired facility.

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

-- NARROW CREATE RELEASE CANDIDATE ONLY; NOT APPLIED.
-- Requires exact retirement foundation first; no previous broad C/D proposal.
-- Deployment wrapper must be transaction, reviewed catalog and lock/statement timeout.
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='hospitals' AND column_name='retired_at')
 OR to_regprocedure('public._retirement_lock_hospitals(uuid[])') IS NULL
 THEN RAISE EXCEPTION 'HOSPITAL_LIFECYCLE_FOUNDATION_REQUIRED'; END IF;
END $$;
ALTER TABLE public.organization_facility_claims ADD COLUMN IF NOT EXISTS additional_facility_claim boolean NOT NULL DEFAULT false;
-- Existing legacy ownership claims remain unchanged. Additional claim transfer may
-- never attach another organization's historical clinical or fleet records.
CREATE OR REPLACE FUNCTION public._additional_claim_history_free(hid uuid)
RETURNS boolean LANGUAGE SQL STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
 SELECT NOT EXISTS(SELECT 1 FROM public.visits WHERE hospital_id=hid)
  AND NOT EXISTS(SELECT 1 FROM public.emergency_requests WHERE hospital_id=hid)
  AND NOT EXISTS(SELECT 1 FROM public.insurance_billing WHERE hospital_id=hid)
  AND NOT EXISTS(SELECT 1 FROM public.ambulances WHERE hospital_id=hid)
  AND NOT EXISTS(SELECT 1 FROM public.doctors WHERE hospital_id=hid)
$$;
REVOKE ALL ON FUNCTION public._additional_claim_history_free(uuid) FROM PUBLIC,anon,authenticated;

-- Tri-state marker: NULL legacy, TRUE managed pending, FALSE managed approved.
ALTER TABLE public.hospitals ADD COLUMN IF NOT EXISTS management_activation_pending boolean DEFAULT NULL;

CREATE OR REPLACE FUNCTION public.guard_managed_facility_activation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' AND NEW.management_activation_pending IS FALSE THEN RAISE EXCEPTION 'FACILITY_CREATION_MARKER_IMMUTABLE'; END IF;
  IF TG_OP = 'UPDATE' AND OLD.management_activation_pending IS NOT NULL THEN
    IF NEW.organization_id IS DISTINCT FROM OLD.organization_id THEN RAISE EXCEPTION 'FACILITY_OWNERSHIP_IMMUTABLE'; END IF;
    IF NEW.place_id IS DISTINCT FROM OLD.place_id THEN RAISE EXCEPTION 'FACILITY_PROVIDER_IDENTITY_IMMUTABLE'; END IF;
    IF NEW.provider_type IS DISTINCT FROM OLD.provider_type THEN RAISE EXCEPTION 'FACILITY_PROVIDER_IDENTITY_IMMUTABLE'; END IF;
    IF OLD.management_activation_pending IS FALSE THEN
      IF NEW.provider_type IS DISTINCT FROM OLD.provider_type THEN RAISE EXCEPTION 'FACILITY_PROVIDER_IDENTITY_IMMUTABLE'; END IF;
      IF NEW.verified IS NOT TRUE OR NEW.verification_status IS DISTINCT FROM 'verified' THEN
        IF NOT public.p_is_admin() THEN RAISE EXCEPTION 'PLATFORM_ADMIN_REQUIRED'; END IF;
        -- Explicit platform verification downgrade revokes readiness again.
        NEW.management_activation_pending := true;
      ELSE
        NEW.management_activation_pending := false;
        RETURN NEW;
      END IF;
    END IF;
    -- Ordinary UPDATE cannot clear the marker or activate early.
    NEW.management_activation_pending := true;
    IF NEW.verified IS TRUE AND NEW.verification_status = 'verified' THEN
      IF NOT public.p_is_admin() OR NOT EXISTS (
        SELECT 1 FROM public.organizations o WHERE o.id = NEW.organization_id
          AND o.is_active IS TRUE AND o.verification_status = 'verified'
      ) OR NOT EXISTS (
        SELECT 1 FROM public.organization_verification_documents d
        WHERE d.organization_id = NEW.organization_id AND d.facility_id = NEW.id
          AND d.review_status = 'accepted'
          AND (d.facility_claim_id IS NULL OR EXISTS(
            SELECT 1 FROM public.organization_facility_claims c
            WHERE c.id=d.facility_claim_id AND c.organization_id=NEW.organization_id
              AND c.facility_id=NEW.id AND c.additional_facility_claim AND c.status='approved'))
      ) THEN RAISE EXCEPTION 'FACILITY_APPROVAL_EVIDENCE_REQUIRED'; END IF;
      NEW.management_activation_pending := false;
      NEW.emergency_eligible := NEW.provider_type = 'hospital';
      -- Verification does not activate; operational status must be set separately.
      NEW.status := 'offline'; NEW.booking_eligible := false; NEW.dispatch_eligible := false;
      RETURN NEW;
    END IF;
  ELSIF TG_OP = 'UPDATE' AND NEW.management_activation_pending IS NOT NULL THEN
    -- Only the marked approved ownership claim may move a legacy unowned shadow
    -- into the managed lane; no ordinary update can forge this transition.
    IF NEW.management_activation_pending IS DISTINCT FROM true OR OLD.organization_id IS NOT NULL
      OR NEW.organization_id IS NULL OR OLD.retired_at IS NOT NULL OR NOT public.p_is_admin()
      OR NOT EXISTS(SELECT 1 FROM public.organization_facility_claims c
        JOIN public.organization_verification_documents d ON d.facility_claim_id=c.id
        WHERE c.facility_id=OLD.id AND c.organization_id=NEW.organization_id
          AND c.additional_facility_claim AND c.status='approved'
          AND d.organization_id=c.organization_id AND d.facility_id=c.facility_id
          AND d.review_status='accepted')
    THEN RAISE EXCEPTION 'FACILITY_CREATION_MARKER_IMMUTABLE'; END IF;
  END IF;
  IF NEW.management_activation_pending THEN
    NEW.verified := false;
    IF NEW.verification_status NOT IN ('pending','changes_requested','rejected') OR NEW.verification_status IS NULL THEN
      NEW.verification_status := 'pending';
    END IF;
    NEW.status := 'offline';
    NEW.emergency_eligible := false;
    NEW.booking_eligible := false;
    NEW.dispatch_eligible := false;
  END IF;
  RETURN NEW;
END;
$$;
-- Sort after normalize_hosp_bed_state and trg_sync_dispatch_eligibility.
DROP TRIGGER IF EXISTS zz_guard_managed_facility_activation ON public.hospitals;
CREATE TRIGGER zz_guard_managed_facility_activation BEFORE INSERT OR UPDATE ON public.hospitals
FOR EACH ROW EXECUTE FUNCTION public.guard_managed_facility_activation();

-- Exact textual identity is a review signal, not an automatic merge.
CREATE OR REPLACE FUNCTION public.managed_facility_identity_key(p_name text,p_address text)
RETURNS text LANGUAGE SQL IMMUTABLE SET search_path=public,pg_temp AS $$
 SELECT lower(regexp_replace(btrim(coalesce(p_name,'')),'[[:space:]]+',' ','g')) || chr(31) ||
        lower(regexp_replace(btrim(coalesce(p_address,'')),'[[:space:]]+',' ','g'))
$$;
CREATE OR REPLACE FUNCTION public.guard_managed_facility_identity()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_key text := public.managed_facility_identity_key(NEW.name,NEW.address);
BEGIN
  IF TG_OP='UPDATE' AND v_key=public.managed_facility_identity_key(OLD.name,OLD.address) THEN RETURN NEW; END IF;
  -- All writers, including legacy import and onboarding, acquire the same key.
  -- Existing legacy-to-legacy collisions are grandfathered; never rewrite/merge.
  PERFORM pg_advisory_xact_lock(hashtextextended(v_key,42));
  IF EXISTS(SELECT 1 FROM public.hospitals h
    WHERE h.id IS DISTINCT FROM NEW.id
      AND public.managed_facility_identity_key(h.name,h.address)=v_key
      AND (NEW.management_activation_pending IS NOT NULL OR h.management_activation_pending IS NOT NULL OR h.retired_at IS NOT NULL))
  THEN RAISE EXCEPTION 'FACILITY_IDENTITY_MANUAL_REVIEW_REQUIRED'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS yyz_guard_managed_facility_identity ON public.hospitals;
CREATE TRIGGER yyz_guard_managed_facility_identity BEFORE INSERT OR UPDATE OF name,address ON public.hospitals
FOR EACH ROW EXECUTE FUNCTION public.guard_managed_facility_identity();
REVOKE ALL ON FUNCTION public.guard_managed_facility_identity() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.guard_managed_facility_activation() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.request_additional_hospital(
  p_organization_id uuid, p_existing_facility_id uuid, p_name text, p_address text,
  p_latitude double precision, p_longitude double precision, p_documents jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_actor_org uuid;
  v_org public.organizations%ROWTYPE; v_h public.hospitals%ROWTYPE;
  v_claim public.organization_facility_claims%ROWTYPE;
  v_doc jsonb; v_path text; v_kind text; v_name text; v_mime text; v_size_text text;
  v_existing_doc public.organization_verification_documents%ROWTYPE;
  v_ids uuid[]; v_prelock_id uuid; v_new integer := 0; v_created boolean := false;
BEGIN
  SELECT role, organization_id INTO v_role,v_actor_org FROM public.profiles WHERE id=v_actor
    AND (role='admin' OR onboarding_status='complete');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('admin','org_admin')
    OR p_organization_id IS NULL
    OR (v_role='org_admin' AND v_actor_org IS DISTINCT FROM p_organization_id)
  THEN RAISE EXCEPTION 'FACILITY_CREATION_FORBIDDEN'; END IF;

  -- Serializes this receiver's search/create + claim decisions. Legacy writer
  -- uniqueness is still enforced by coordinate/place_id indexes; see design caveat.
  PERFORM pg_advisory_xact_lock(hashtextextended('additional-hospital-create', 0));
  -- Identity lock precedes organization lock, including in legacy writer races.
  IF p_existing_facility_id IS NULL THEN
    IF length(btrim(coalesce(p_name,''))) NOT BETWEEN 2 AND 160
      OR length(btrim(coalesce(p_address,''))) NOT BETWEEN 4 AND 240
      OR p_latitude IS NULL OR p_longitude IS NULL
      OR NOT (p_latitude BETWEEN -90 AND 90 AND p_longitude BETWEEN -180 AND 180)
    THEN RAISE EXCEPTION 'FACILITY_IDENTITY_INVALID'; END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(public.managed_facility_identity_key(p_name,p_address),42));
  END IF;

  IF p_existing_facility_id IS NOT NULL THEN
    v_prelock_id := p_existing_facility_id;
  ELSE
    SELECT array_agg(id) INTO v_ids FROM public.hospitals
    WHERE public.managed_facility_identity_key(name,address)=public.managed_facility_identity_key(p_name,p_address)
      OR (latitude=p_latitude AND longitude=p_longitude);
    IF cardinality(v_ids)>1 THEN RAISE EXCEPTION 'FACILITY_IDENTITY_AMBIGUOUS'; END IF;
    v_prelock_id := v_ids[1];
  END IF;
  IF v_prelock_id IS NOT NULL THEN
    PERFORM public._retirement_lock_hospitals(ARRAY[v_prelock_id]);
  END IF;
  -- Match canonical review lock order (claim -> organization -> facility).
  IF p_existing_facility_id IS NOT NULL THEN
    PERFORM id FROM public.organization_facility_claims
      WHERE organization_id=p_organization_id AND facility_id=p_existing_facility_id FOR UPDATE;
  END IF;
  SELECT * INTO v_org FROM public.organizations WHERE id=p_organization_id FOR UPDATE;
  IF NOT FOUND OR v_org.organization_type <> 'hospital' OR v_org.is_active IS NOT TRUE
    OR v_org.verification_status <> 'verified' THEN RAISE EXCEPTION 'APPROVED_HOSPITAL_ORGANIZATION_REQUIRED'; END IF;

  IF p_existing_facility_id IS NOT NULL THEN
    SELECT * INTO v_h FROM public.hospitals WHERE id=p_existing_facility_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'FACILITY_SELECTION_INVALID'; END IF;
  ELSE
    SELECT array_agg(id) INTO v_ids FROM public.hospitals
    WHERE public.managed_facility_identity_key(name,address)=public.managed_facility_identity_key(p_name,p_address)
      OR (latitude=p_latitude AND longitude=p_longitude);
    IF cardinality(v_ids)>1 THEN RAISE EXCEPTION 'FACILITY_IDENTITY_AMBIGUOUS'; END IF;
    IF v_ids[1] IS DISTINCT FROM v_prelock_id THEN RAISE EXCEPTION 'FACILITY_IDENTITY_CHANGED_RESEARCH_REQUIRED'; END IF;
    IF cardinality(v_ids)=1 THEN
      SELECT * INTO v_h FROM public.hospitals WHERE id=v_ids[1] FOR UPDATE;
      -- Conflicting coordinates and identity must never silently claim the wrong facility.
      IF public.managed_facility_identity_key(v_h.name,v_h.address)<>public.managed_facility_identity_key(p_name,p_address)
      THEN RAISE EXCEPTION 'FACILITY_SELECTION_REQUIRED'; END IF;
    ELSE
      BEGIN
        INSERT INTO public.hospitals(name,address,latitude,longitude,coordinates,organization_id,
          org_admin_id,provider_type,provider_source,type,verified,verification_status,status,
          emergency_eligible,booking_eligible,dispatch_eligible,management_activation_pending)
        VALUES(btrim(p_name),btrim(p_address),p_latitude,p_longitude,
          public.ST_SetSRID(public.ST_MakePoint(p_longitude,p_latitude),4326),p_organization_id,
          CASE WHEN v_role='org_admin' THEN v_actor ELSE NULL END,'hospital','manual_seed','standard',
          false,'pending','offline',false,false,false,true) RETURNING * INTO v_h;
        v_created := true;
      EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'FACILITY_IDENTITY_CHANGED_RESEARCH_REQUIRED';
      END;
    END IF;
  END IF;

  IF v_h.retired_at IS NOT NULL THEN RAISE EXCEPTION 'FACILITY_RETIRED'; END IF;
  IF v_h.provider_type IS DISTINCT FROM 'hospital' THEN RAISE EXCEPTION 'FACILITY_SELECTION_INVALID'; END IF;
  IF NOT v_created AND v_h.organization_id=p_organization_id THEN
    RETURN jsonb_build_object('outcome','existing','facilityId',v_h.id,'verificationStatus',v_h.verification_status);
  END IF;
  IF v_h.organization_id IS NOT NULL AND v_h.organization_id<>p_organization_id
  THEN RAISE EXCEPTION 'FACILITY_UNAVAILABLE'; END IF;
  IF NOT v_created THEN
    IF p_existing_facility_id IS NULL THEN RAISE EXCEPTION 'FACILITY_SELECTION_REQUIRED'; END IF;
    -- Existing queue is verification_status=pending. Do not alter external
    -- discovery/ownership or force a previously verified facility into this lane.
    IF v_h.verified IS TRUE OR v_h.verification_status IS DISTINCT FROM 'pending'
      OR v_h.status IS DISTINCT FROM 'offline' OR v_h.dispatch_eligible IS TRUE
      OR v_h.booking_eligible IS TRUE OR v_h.emergency_eligible IS TRUE
      OR NOT public._additional_claim_history_free(v_h.id)
      THEN RAISE EXCEPTION 'FACILITY_MANUAL_REVIEW_REQUIRED'; END IF;
    IF EXISTS (SELECT 1 FROM public.organization_facility_claims WHERE facility_id=v_h.id
         AND organization_id<>p_organization_id AND status IN ('pending','changes_requested','approved'))
    THEN RAISE EXCEPTION 'FACILITY_UNAVAILABLE'; END IF;
    SELECT * INTO v_claim FROM public.organization_facility_claims
      WHERE organization_id=p_organization_id AND facility_id=v_h.id FOR UPDATE;
    IF FOUND AND (NOT v_claim.additional_facility_claim OR v_claim.status IN ('approved','rejected','withdrawn')) THEN
      RAISE EXCEPTION 'FACILITY_MANUAL_REVIEW_REQUIRED';
    END IF;
    IF NOT FOUND THEN
      INSERT INTO public.organization_facility_claims(organization_id,facility_id,submitted_by,status,additional_facility_claim)
      VALUES(p_organization_id,v_h.id,v_actor,'pending',true) RETURNING * INTO v_claim;
    END IF;
  END IF;

  IF jsonb_typeof(p_documents) IS DISTINCT FROM 'array' OR jsonb_array_length(p_documents)>3
  THEN RAISE EXCEPTION 'DOCUMENTS_INVALID'; END IF;
  FOR v_doc IN SELECT value FROM jsonb_array_elements(p_documents) LOOP
    v_path := btrim(coalesce(v_doc->>'storagePath',''));
    v_kind := lower(btrim(coalesce(v_doc->>'documentType','other')));
    v_name := btrim(coalesce(v_doc->>'originalName',''));
    IF v_kind NOT IN ('registration','license','identity','other') OR length(v_name) NOT BETWEEN 1 AND 180
      OR v_path NOT LIKE 'onboarding/'||v_actor::text||'/%' OR position('..' in v_path)>0
      OR lower(storage.extension(v_path)) NOT IN ('pdf','jpg','jpeg','png')
    THEN RAISE EXCEPTION 'DOCUMENT_METADATA_INVALID'; END IF;
    SELECT lower(o.metadata->>'mimetype'),o.metadata->>'size' INTO v_mime,v_size_text
      FROM storage.objects o WHERE o.bucket_id='documents' AND o.name=v_path;
    IF NOT FOUND OR v_mime IS NULL OR v_mime NOT IN ('application/pdf','image/jpeg','image/png')
      OR v_size_text IS NULL OR v_size_text !~ '^[0-9]{1,8}$'
      OR v_size_text::bigint NOT BETWEEN 1 AND 10485760 THEN RAISE EXCEPTION 'DOCUMENT_FILE_INVALID'; END IF;
    SELECT * INTO v_existing_doc FROM public.organization_verification_documents WHERE storage_path=v_path;
    IF FOUND THEN
      IF v_existing_doc.organization_id IS DISTINCT FROM p_organization_id
        OR v_existing_doc.facility_id IS DISTINCT FROM v_h.id
        OR v_existing_doc.facility_claim_id IS DISTINCT FROM v_claim.id
        OR v_existing_doc.uploaded_by IS DISTINCT FROM v_actor
      THEN RAISE EXCEPTION 'DOCUMENT_ALREADY_ASSIGNED'; END IF;
      CONTINUE;
    END IF;
    INSERT INTO public.organization_verification_documents(organization_id,facility_id,facility_claim_id,
      uploaded_by,document_type,storage_path,original_name,mime_type,size_bytes)
    VALUES(p_organization_id,v_h.id,v_claim.id,v_actor,v_kind,v_path,v_name,v_mime,v_size_text::bigint);
    v_new := v_new+1;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM public.organization_verification_documents d
      WHERE d.organization_id=p_organization_id AND d.facility_id=v_h.id
      AND d.facility_claim_id IS NOT DISTINCT FROM v_claim.id)
  THEN RAISE EXCEPTION 'FACILITY_EVIDENCE_REQUIRED'; END IF;
  IF v_claim.status='changes_requested' AND v_new>0 THEN
    UPDATE public.organization_facility_claims SET status='pending',review_note=NULL,reviewed_at=NULL,
      reviewed_by=NULL,updated_at=now() WHERE id=v_claim.id RETURNING * INTO v_claim;
  END IF;
  RETURN jsonb_build_object('outcome',CASE WHEN v_created THEN 'verification_pending' ELSE 'claim_review' END,
    'facilityId',v_h.id,'verificationStatus',v_h.verification_status,'claimId',v_claim.id,'claimStatus',v_claim.status);
END;
$$;
REVOKE ALL ON FUNCTION public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.search_additional_hospital_candidates(p_organization_id uuid,p_query text)
RETURNS TABLE(id uuid,name text,address text,verified boolean,action text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public AS $$
DECLARE v_actor uuid:=auth.uid(); v_query text:=btrim(coalesce(p_query,''));
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id
    WHERE p.id=v_actor AND p.role='org_admin' AND p.onboarding_status='complete'
      AND o.id=p_organization_id AND o.organization_type='hospital' AND o.is_active IS TRUE
      AND o.verification_status='verified'
  ) THEN RAISE EXCEPTION 'FACILITY_CREATION_FORBIDDEN'; END IF;
  IF length(v_query) NOT BETWEEN 2 AND 80 THEN RETURN; END IF;
  RETURN QUERY SELECT h.id,h.name,h.address,coalesce(h.verified,false),
    CASE WHEN h.retired_at IS NOT NULL THEN 'unavailable'
      WHEN h.organization_id=p_organization_id THEN 'existing'
      WHEN h.organization_id IS NOT NULL OR h.verified IS TRUE
        OR h.verification_status IS DISTINCT FROM 'pending' OR h.status IS DISTINCT FROM 'offline'
        OR h.dispatch_eligible IS TRUE OR h.booking_eligible IS TRUE OR h.emergency_eligible IS TRUE
        OR NOT public._additional_claim_history_free(h.id)
        OR EXISTS(SELECT 1 FROM public.organization_facility_claims c WHERE c.facility_id=h.id
          AND c.organization_id<>p_organization_id AND c.status IN('pending','changes_requested','approved'))
        OR EXISTS(SELECT 1 FROM public.organization_facility_claims c WHERE c.facility_id=h.id
          AND c.organization_id=p_organization_id AND (NOT c.additional_facility_claim OR c.status IN('approved','rejected','withdrawn')))
      THEN 'unavailable' ELSE 'claim' END
  FROM public.hospitals h
  WHERE h.provider_type='hospital' AND (strpos(lower(coalesce(h.name,'')),lower(v_query))>0
      OR strpos(lower(coalesce(h.address,'')),lower(v_query))>0)
  ORDER BY CASE WHEN strpos(lower(coalesce(h.name,'')),lower(v_query))=1 THEN 0 ELSE 1 END,h.name,h.id
  LIMIT 12;
END $$;
REVOKE ALL ON FUNCTION public.search_additional_hospital_candidates(uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.search_additional_hospital_candidates(uuid,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.review_console_facility_claim(p_claim_id uuid, p_decision text, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_decision TEXT := LOWER(BTRIM(COALESCE(p_decision, '')));
    v_note TEXT := NULLIF(BTRIM(COALESCE(p_note, '')), '');
    v_status TEXT;
    v_claim public.organization_facility_claims%ROWTYPE;
    v_facility public.hospitals%ROWTYPE;
    v_org public.organizations%ROWTYPE;
    v_prelock_facility uuid;
BEGIN
    IF v_actor_id IS NULL OR NOT public.p_is_admin() THEN
        RAISE EXCEPTION 'PLATFORM_ADMIN_REQUIRED';
    END IF;

    v_status := CASE v_decision
        WHEN 'approve' THEN 'approved'
        WHEN 'reject' THEN 'rejected'
        WHEN 'request_changes' THEN 'changes_requested'
        ELSE NULL
    END;

    IF v_status IS NULL THEN
        RAISE EXCEPTION 'CLAIM_DECISION_INVALID';
    END IF;
    IF LENGTH(COALESCE(v_note, '')) > 1000 THEN
        RAISE EXCEPTION 'REVIEW_NOTE_INVALID';
    END IF;
    IF v_status IN ('rejected', 'changes_requested') AND v_note IS NULL THEN
        RAISE EXCEPTION 'REVIEW_NOTE_REQUIRED';
    END IF;

    SELECT facility_id INTO v_prelock_facility FROM public.organization_facility_claims WHERE id=p_claim_id;
    IF v_prelock_facility IS NULL THEN RAISE EXCEPTION 'FACILITY_CLAIM_NOT_FOUND'; END IF;
    PERFORM public._retirement_lock_hospitals(ARRAY[v_prelock_facility]);
    SELECT * INTO v_claim
    FROM public.organization_facility_claims
    WHERE id = p_claim_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'FACILITY_CLAIM_NOT_FOUND';
    END IF;

    SELECT * INTO v_org
    FROM public.organizations
    WHERE id = v_claim.organization_id
    FOR UPDATE;

    SELECT * INTO v_facility
    FROM public.hospitals
    WHERE id = v_claim.facility_id
    FOR UPDATE;

    IF v_facility.retired_at IS NOT NULL AND v_status='approved' THEN RAISE EXCEPTION 'FACILITY_RETIRED'; END IF;
    IF v_claim.additional_facility_claim AND v_claim.status IN ('approved','rejected','withdrawn') THEN
      -- Do not mutate a resolved claim or remove an existing ownership link.
      IF v_claim.status<>v_status THEN RAISE EXCEPTION 'FACILITY_CLAIM_ALREADY_RESOLVED'; END IF;
      RETURN jsonb_build_object('success',true,'claimId',v_claim.id,'organizationId',v_claim.organization_id,
        'facilityId',v_claim.facility_id,'status',v_claim.status,
        'facilityOwnershipLinked',v_claim.status='approved' AND v_facility.organization_id=v_claim.organization_id,
        'organizationVerificationStatus',v_org.verification_status,'facilityVerificationStatus',v_facility.verification_status,
        'facilityDispatchEligible',v_facility.dispatch_eligible);
    END IF;
    IF v_status = 'approved' THEN
        IF v_org.verification_status = 'rejected' THEN
            RAISE EXCEPTION 'ORGANIZATION_REJECTED';
        END IF;
        IF NOT EXISTS (
            SELECT 1
            FROM public.organization_verification_documents evidence
            WHERE evidence.organization_id = v_claim.organization_id
              AND evidence.facility_claim_id = v_claim.id
              AND evidence.review_status = 'accepted'
        ) THEN
            RAISE EXCEPTION 'ACCEPTED_CLAIM_EVIDENCE_REQUIRED';
        END IF;
        IF v_facility.organization_id IS NOT NULL
           AND v_facility.organization_id IS DISTINCT FROM v_claim.organization_id THEN
            RAISE EXCEPTION 'FACILITY_ALREADY_OWNED';
        END IF;

        IF v_claim.additional_facility_claim THEN
            IF v_org.organization_type<>'hospital' OR v_org.is_active IS NOT TRUE OR v_org.verification_status<>'verified'
              OR v_facility.organization_id IS NOT NULL OR v_facility.provider_type IS DISTINCT FROM 'hospital'
              OR v_facility.verified IS TRUE OR v_facility.verification_status IS DISTINCT FROM 'pending'
              OR v_facility.status IS DISTINCT FROM 'offline' OR v_facility.booking_eligible IS TRUE
              OR v_facility.emergency_eligible IS TRUE OR v_facility.dispatch_eligible IS TRUE
              OR NOT public._additional_claim_history_free(v_facility.id)
            THEN RAISE EXCEPTION 'FACILITY_MANUAL_REVIEW_REQUIRED'; END IF;
            -- Establish the approved claim in the same transaction before the
            -- guarded NULL->TRUE activation transition; rollback together.
            UPDATE public.organization_facility_claims SET status='approved' WHERE id=p_claim_id;
            UPDATE public.hospitals SET organization_id=v_claim.organization_id,
              org_admin_id=v_claim.submitted_by,management_activation_pending=true,
              verified=false,verification_status='pending',status='offline',
              emergency_eligible=false,booking_eligible=false,dispatch_eligible=false,updated_at=now()
            WHERE id=v_claim.facility_id RETURNING * INTO v_facility;
        ELSE
            UPDATE public.hospitals SET organization_id=v_claim.organization_id,
              org_admin_id=COALESCE(org_admin_id,v_claim.submitted_by),updated_at=now()
            WHERE id=v_claim.facility_id RETURNING * INTO v_facility;
        END IF;
    END IF;

    UPDATE public.organization_facility_claims
    SET status = v_status,
        review_note = v_note,
        reviewed_at = NOW(),
        reviewed_by = v_actor_id,
        updated_at = NOW()
    WHERE id = p_claim_id
    RETURNING * INTO v_claim;

    RETURN jsonb_build_object(
        'success', true,
        'claimId', v_claim.id,
        'organizationId', v_claim.organization_id,
        'facilityId', v_claim.facility_id,
        'status', v_claim.status,
        'facilityOwnershipLinked',
            v_status = 'approved'
            AND v_facility.organization_id = v_claim.organization_id,
        'organizationVerificationStatus', v_org.verification_status,
        'facilityVerificationStatus', v_facility.verification_status,
        'facilityDispatchEligible', v_facility.dispatch_eligible
    );
END;
$function$;


DO $grants$ DECLARE n text; BEGIN
 FOREACH n IN ARRAY ARRAY['request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)','search_additional_hospital_candidates(uuid,text)','request_hospital_retirement_review(uuid,uuid,uuid,text)','resolve_hospital_retirement_review(uuid,uuid,text,text)','list_hospital_retirement_reviews()','approve_hospital_retirement_review(uuid,uuid,text)'] LOOP
 IF NOT has_function_privilege('authenticated','public.'||n,'EXECUTE') OR has_function_privilege('anon','public.'||n,'EXECUTE') OR has_function_privilege('service_role','public.'||n,'EXECUTE') THEN RAISE EXCEPTION 'Hospital joint RPC scope changed: %',n; END IF;
 END LOOP;
 IF NOT has_function_privilege('service_role','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE') OR has_function_privilege('authenticated','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE') OR has_function_privilege('anon','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE') THEN RAISE EXCEPTION 'Discovery scope changed'; END IF;
 IF has_function_privilege('authenticated','public.delete_hospital_by_admin(uuid)','EXECUTE') OR has_function_privilege('service_role','public.delete_hospital_by_admin(uuid)','EXECUTE') OR has_function_privilege('anon','public.delete_hospital_by_admin(uuid)','EXECUTE') THEN RAISE EXCEPTION 'Destructive receiver still exposed'; END IF;
END $grants$;

$candidate$;
 EXECUTE $fixture_payload$DO $fixture$
DECLARE
  run_tag text:=coalesce(nullif(current_setting('ivisit.create_fixture_run',true),''),gen_random_uuid()::text);
  a uuid:=md5(run_tag||':actor')::uuid; platform uuid:=md5(run_tag||':platform')::uuid; other_actor uuid:=md5(run_tag||':other_actor')::uuid;
  o uuid:=md5(run_tag||':org')::uuid; other_org uuid:=md5(run_tag||':other_org')::uuid;
  r jsonb; hospital uuid; shadow uuid; claim uuid; legacy_shadow uuid; legacy_claim uuid; legacy_status text; p text;
  duplicate_tag text:=run_tag; caught boolean; new_id uuid; retirement_token uuid:=gen_random_uuid(); approval jsonb;
BEGIN
  INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
    raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
  SELECT x,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',
    x::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false
    FROM unnest(ARRAY[a,platform,other_actor]) x;
  INSERT INTO public.organizations(id,name,organization_type,verification_status,is_active)
    VALUES(o,'Disposable hospital org '||duplicate_tag,'hospital','verified',true),
          (other_org,'Disposable other org '||duplicate_tag,'hospital','verified',true);
  UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=o WHERE id=a;
  UPDATE public.profiles SET role='admin' WHERE id=platform;
  UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=other_org WHERE id=other_actor;
  PERFORM set_config('request.jwt.claim.sub',a::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
  p:='onboarding/'||a::text||'/'||duplicate_tag||'.pdf';
  INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents',p,'{"mimetype":"application/pdf","size":30}');
  r:=public.request_additional_hospital(o,NULL,'Disposable test '||duplicate_tag,'Synthetic test address',-72.145903,43.421073,
    jsonb_build_array(jsonb_build_object('storagePath',p,'originalName','fixture.pdf','documentType','license')));
  hospital:=(r->>'facilityId')::uuid;
  IF r->>'outcome'<>'verification_pending' OR NOT EXISTS(SELECT 1 FROM public.hospitals
    WHERE id=hospital AND management_activation_pending AND NOT verified AND verification_status='pending'
      AND status='offline' AND NOT booking_eligible AND NOT dispatch_eligible AND NOT emergency_eligible)
    THEN RAISE EXCEPTION 'CREATE_PENDING_ASSERTION'; END IF;
  r:=public.request_additional_hospital(o,hospital,NULL,NULL,NULL,NULL,'[]');
  IF (r->>'facilityId')::uuid<>hospital OR r->>'outcome'<>'existing' THEN RAISE EXCEPTION 'IDEMPOTENCY_ASSERTION'; END IF;
  PERFORM public.update_hospital_by_admin(hospital,'{"status":"available"}');
  IF EXISTS(SELECT 1 FROM public.hospitals WHERE id=hospital AND (status='available' OR booking_eligible OR dispatch_eligible))
    THEN RAISE EXCEPTION 'BYPASS_ASSERTION'; END IF;
  -- Verification-pending bed setup cannot activate; do not erase counts.
  PERFORM public.update_hospital_by_admin(hospital,'{"available_beds":4,"total_beds":12,"status":"available"}');
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=hospital AND status='offline'
    AND available_beds=4 AND total_beds=12 AND NOT booking_eligible AND NOT dispatch_eligible)
    THEN RAISE EXCEPTION 'PENDING_BED_SETUP_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.update_hospital_by_admin(hospital,'{"place_id":"demo:forged"}');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_PROVIDER_IDENTITY_IMMUTABLE' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'PROVIDER_IDENTITY_BYPASS_ASSERTION'; END IF;
  IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id=hospital AND h.booking_eligible=true AND h.status='available')
    OR EXISTS(SELECT 1 FROM public.hospitals h JOIN public.organizations org ON org.id=h.organization_id
      WHERE h.id=hospital AND h.provider_type='hospital' AND h.status='available' AND h.emergency_eligible=true
        AND h.dispatch_eligible=true AND org.is_active=true AND org.verification_status='verified')
    THEN RAISE EXCEPTION 'STALE_ID_PENDING_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.book_scheduled_visit(hospital,'General','in_person',now()+interval '2 days',gen_random_uuid(),NULL);
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='Facility is not available for booking' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'ACTUAL_BOOKING_RECEIVER_STALE_ID_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.create_emergency_v4(a,jsonb_build_object('hospital_id',hospital,'service_type','ambulance'),'{"method":"cash"}');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='HOSPITAL_NOT_EMERGENCY_COMMIT_ELIGIBLE' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'ACTUAL_DISPATCH_RECEIVER_STALE_ID_ASSERTION'; END IF;
  PERFORM set_config('request.jwt.claim.sub',other_actor::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',other_actor,'role','authenticated')::text,true);
  caught:=false;
  BEGIN PERFORM public.request_additional_hospital(o,hospital,NULL,NULL,NULL,NULL,'[]');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_CREATION_FORBIDDEN' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'CROSS_ORG_ASSERTION'; END IF;
  UPDATE public.profiles SET role='patient' WHERE id=other_actor;
  caught:=false;
  BEGIN PERFORM public.request_additional_hospital(other_org,NULL,'Unauthorized', 'Synthetic address',-71.1,41.2,'[]');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_CREATION_FORBIDDEN' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'PATIENT_DENIAL_ASSERTION'; END IF;
  UPDATE public.profiles SET role='org_admin' WHERE id=other_actor;
  PERFORM set_config('request.jwt.claim.sub',platform::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',platform,'role','authenticated')::text,true);
  caught:=false;
  BEGIN PERFORM public.update_hospital_by_admin(hospital,'{"verified":true,"verification_status":"verified"}');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_APPROVAL_EVIDENCE_REQUIRED' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'EVIDENCE_GATE_ASSERTION'; END IF;
  -- Use the actual canonical reviewer, not direct evidence updates.
  PERFORM public.review_organization_verification_document(id,'accept') FROM public.organization_verification_documents WHERE facility_id=hospital;
  PERFORM public.update_hospital_by_admin(hospital,'{"verified":true,"verification_status":"verified"}');
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=hospital AND verified AND NOT management_activation_pending
      AND status='offline' AND NOT booking_eligible AND NOT dispatch_eligible)
    THEN RAISE EXCEPTION 'APPROVAL_WITHOUT_ACTIVATION_ASSERTION'; END IF;
  -- A verified facility is still unavailable to stale-ID booking/dispatch predicates.
  IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id=hospital AND h.booking_eligible=true AND h.status='available')
    OR EXISTS(SELECT 1 FROM public.hospitals h JOIN public.organizations org ON org.id=h.organization_id
      WHERE h.id=hospital AND h.provider_type='hospital' AND h.status='available' AND h.emergency_eligible=true
        AND h.dispatch_eligible=true AND org.is_active=true AND org.verification_status='verified')
    THEN RAISE EXCEPTION 'STALE_ID_POST_APPROVAL_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.book_scheduled_visit(hospital,'General','in_person',now()+interval '2 days',gen_random_uuid(),NULL);
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='Facility is not available for booking' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'ACTUAL_BOOKING_RECEIVER_STALE_ID_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.create_emergency_v4(a,jsonb_build_object('hospital_id',hospital,'service_type','ambulance'),'{"method":"cash"}');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='HOSPITAL_NOT_EMERGENCY_COMMIT_ELIGIBLE' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'ACTUAL_DISPATCH_RECEIVER_STALE_ID_ASSERTION'; END IF;
  -- The approved, formerly pending marker remains distinguishable from legacy.
  caught:=false;
  BEGIN INSERT INTO public.hospitals(name,address,latitude,longitude)
  VALUES('Disposable test '||duplicate_tag,'Synthetic test address',-72.145904,43.421073);
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_IDENTITY_MANUAL_REVIEW_REQUIRED' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'APPROVED_IDENTITY_COLLISION_ASSERTION'; END IF;
  -- Operational activation is separate and must preserve setup inventory.
  PERFORM public.update_hospital_by_admin(hospital,'{"available_beds":4,"total_beds":12,"status":"available"}');
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=hospital AND status='available'
    AND available_beds=4 AND booking_eligible AND dispatch_eligible AND verified)
    THEN RAISE EXCEPTION 'EXPLICIT_ACTIVATION_ASSERTION'; END IF;
  -- Platform creation requires explicit approved target and actor-owned evidence.
  p:='onboarding/'||platform::text||'/platform-'||duplicate_tag||'.pdf';
  INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents',p,'{"mimetype":"application/pdf","size":30}');
  caught:=false;
  BEGIN PERFORM public.request_additional_hospital(NULL,NULL,'Platform target required','Synthetic platform address',-71.111,41.22,'[]');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_CREATION_FORBIDDEN' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'PLATFORM_TARGET_REQUIRED_ASSERTION'; END IF;
  r:=public.request_additional_hospital(other_org,NULL,'Disposable platform '||duplicate_tag,'Synthetic platform address',-71.111,41.22,
    jsonb_build_array(jsonb_build_object('storagePath',p,'originalName','platform.pdf','documentType','license')));
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=(r->>'facilityId')::uuid AND organization_id=other_org
    AND org_admin_id IS NULL AND management_activation_pending AND NOT booking_eligible)
    THEN RAISE EXCEPTION 'PLATFORM_EXPLICIT_TARGET_ASSERTION'; END IF;
  UPDATE public.organizations SET verification_status='pending' WHERE id=other_org;
  caught:=false;
  BEGIN PERFORM public.request_additional_hospital(other_org,NULL,'Unapproved target','Synthetic other address',-71.112,41.22,'[]');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='APPROVED_HOSPITAL_ORGANIZATION_REQUIRED' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'UNAPPROVED_TARGET_ASSERTION'; END IF;
  UPDATE public.organizations SET verification_status='verified' WHERE id=other_org;
  -- Actual unowned claim path and repeat submission.
  INSERT INTO public.hospitals(name,address,provider_type,status,verified,verification_status,emergency_eligible)
    VALUES('Disposable shadow '||duplicate_tag,'Synthetic shadow address','hospital','offline',false,'pending',false)
    RETURNING id INTO shadow;
  PERFORM set_config('request.jwt.claim.sub',a::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
  p:='onboarding/'||a::text||'/claim-'||duplicate_tag||'.pdf';
  INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents',p,'{"mimetype":"application/pdf","size":30}');
  r:=public.request_additional_hospital(o,shadow,NULL,NULL,NULL,NULL,
    jsonb_build_array(jsonb_build_object('storagePath',p,'originalName','claim.pdf','documentType','license')));
  claim:=(r->>'claimId')::uuid;
  r:=public.request_additional_hospital(o,shadow,NULL,NULL,NULL,NULL,'[]');
  IF claim IS NULL OR (r->>'claimId')::uuid<>claim OR r->>'claimStatus'<>'pending'
    OR EXISTS(SELECT 1 FROM public.hospitals WHERE id=shadow AND organization_id IS NOT NULL)
    THEN RAISE EXCEPTION 'CLAIM_RETRY_OR_OWNERSHIP_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.review_console_facility_claim(claim,'approve');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='PLATFORM_ADMIN_REQUIRED' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'CLAIM_APPROVAL_RBAC_ASSERTION'; END IF;
  PERFORM set_config('request.jwt.claim.sub',platform::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',platform,'role','authenticated')::text,true);
  caught:=false;
  BEGIN PERFORM public.review_console_facility_claim(claim,'approve');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='ACCEPTED_CLAIM_EVIDENCE_REQUIRED' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'CLAIM_EVIDENCE_GATE_ASSERTION'; END IF;
  PERFORM public.review_organization_verification_document(id,'accept') FROM public.organization_verification_documents WHERE facility_claim_id=claim;
  PERFORM public.review_console_facility_claim(claim,'approve');
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=shadow AND organization_id=o
    AND management_activation_pending AND NOT verified AND verification_status='pending' AND NOT dispatch_eligible AND NOT booking_eligible AND status='offline')
    THEN RAISE EXCEPTION 'CLAIM_OWNERSHIP_ONLY_ASSERTION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.organization_facility_claims WHERE id=claim AND additional_facility_claim AND status='approved')
    THEN RAISE EXCEPTION 'MARKED_CLAIM_ASSERTION'; END IF;
  PERFORM public.review_console_facility_claim(claim,'approve');
  caught:=false;
  BEGIN PERFORM public.review_console_facility_claim(claim,'reject','stale decision');
  EXCEPTION WHEN OTHERS THEN IF SQLERRM='FACILITY_CLAIM_ALREADY_RESOLVED' THEN caught:=true; ELSE RAISE; END IF; END;
  IF NOT caught THEN RAISE EXCEPTION 'APPROVED_CLAIM_REOPEN_ASSERTION'; END IF;
  PERFORM public.update_hospital_by_admin(shadow,'{"verified":true,"verification_status":"verified"}');
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=shadow AND management_activation_pending=false
    AND verified AND status='offline' AND NOT booking_eligible AND NOT dispatch_eligible)
    THEN RAISE EXCEPTION 'CLAIM_VERIFICATION_WITH_EXACT_EVIDENCE_ASSERTION'; END IF;
  -- Historical first-org claim review remains unchanged for an unmarked record.
  INSERT INTO public.hospitals(name,address,provider_type,status,verified,verification_status,emergency_eligible)
    VALUES('Disposable legacy shadow '||duplicate_tag,'Synthetic legacy shadow address','hospital','available',false,'pending',false)
    RETURNING id,status INTO legacy_shadow,legacy_status;
  INSERT INTO public.organization_facility_claims(organization_id,facility_id,submitted_by,status)
    VALUES(o,legacy_shadow,a,'pending') RETURNING id INTO legacy_claim;
  p:='onboarding/'||a::text||'/legacy-claim-'||duplicate_tag||'.pdf';
  INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents',p,'{"mimetype":"application/pdf","size":30}');
  INSERT INTO public.organization_verification_documents(organization_id,facility_id,facility_claim_id,uploaded_by,
    document_type,storage_path,original_name,mime_type,size_bytes,review_status)
    VALUES(o,legacy_shadow,legacy_claim,a,'license',p,'fixture.pdf','application/pdf',30,'accepted');
  PERFORM public.review_console_facility_claim(legacy_claim,'approve');
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=legacy_shadow AND organization_id=o
    AND management_activation_pending IS NULL AND status=legacy_status)
    THEN RAISE EXCEPTION 'LEGACY_CLAIM_SEMANTICS_CHANGED'; END IF;

  -- Fresh synthetic unused facility, not a historical or patient-linked record.
  PERFORM set_config('request.jwt.claim.sub',a::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
  p:='onboarding/'||a::text||'/retire-'||duplicate_tag||'.pdf';
  INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents',p,'{"mimetype":"application/pdf","size":30}');
  r:=public.request_additional_hospital(o,NULL,'Disposable joint retirement '||duplicate_tag,'Synthetic retirement address',-72.145904,43.421074,
    jsonb_build_array(jsonb_build_object('storagePath',p,'originalName','fixture.pdf','documentType','license')));
  new_id:=(r->>'facilityId')::uuid;
  IF r->>'outcome'<>'verification_pending' THEN RAISE EXCEPTION 'JOINT_CREATE_ASSERTION'; END IF;
  r:=public.request_hospital_retirement_review(new_id,o,retirement_token,'synthetic unused facility');
  IF r->>'state'<>'pending' THEN RAISE EXCEPTION 'JOINT_REQUEST_ASSERTION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.list_hospital_retirement_reviews() WHERE request_id=retirement_token AND NOT approval_available)
     THEN RAISE EXCEPTION 'JOINT_OWNER_QUEUE_ASSERTION'; END IF;
  caught:=false;
  BEGIN PERFORM public.approve_hospital_retirement_review(new_id,retirement_token,'synthetic forbidden');
  EXCEPTION WHEN insufficient_privilege THEN caught:=true; END;
  IF NOT caught THEN RAISE EXCEPTION 'JOINT_OWNER_APPROVAL_ASSERTION'; END IF;
  PERFORM set_config('request.jwt.claim.sub',platform::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',platform,'role','authenticated')::text,true);
  IF NOT EXISTS(SELECT 1 FROM public.list_hospital_retirement_reviews() WHERE request_id=retirement_token AND approval_available)
     THEN RAISE EXCEPTION 'JOINT_PLATFORM_QUEUE_ASSERTION'; END IF;
  approval:=public.approve_hospital_retirement_review(new_id,retirement_token,'synthetic verified');
  IF approval->>'state'<>'retired' OR (approval->>'request_id')::uuid<>retirement_token
     THEN RAISE EXCEPTION 'JOINT_APPROVE_ASSERTION: %',approval; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.hospitals WHERE id=new_id AND retired_at IS NOT NULL AND status='offline' AND NOT booking_eligible AND NOT dispatch_eligible AND NOT emergency_eligible)
     THEN RAISE EXCEPTION 'JOINT_MARKER_ASSERTION'; END IF;
  IF EXISTS(SELECT 1 FROM public.list_hospital_retirement_reviews() WHERE request_id=retirement_token)
     THEN RAISE EXCEPTION 'JOINT_RESOLUTION_ASSERTION'; END IF;
  approval:=public.approve_hospital_retirement_review(new_id,retirement_token,'synthetic replay');
  IF approval->>'idempotent'<>'true' THEN RAISE EXCEPTION 'JOINT_REPLAY_ASSERTION'; END IF;
  PERFORM set_config('request.jwt.claim.sub',a::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
  IF NOT EXISTS(SELECT 1 FROM public.search_additional_hospital_candidates(o,'Disposable joint retirement '||duplicate_tag) WHERE id=new_id AND action='unavailable')
     THEN RAISE EXCEPTION 'JOINT_RETIRED_SEARCH_ASSERTION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.organization_verification_documents WHERE facility_id=new_id AND storage_path=p)
     THEN RAISE EXCEPTION 'JOINT_RETAINED_EVIDENCE_ASSERTION'; END IF;
  RAISE NOTICE 'Narrow create / eligibility / authorization / marked + legacy claim fixture passed; rolling back';
END $fixture$;$fixture_payload$;
 RAISE SQLSTATE 'ZC002' USING MESSAGE='JOINT_DISPOSABLE_SUBTRANSACTION_PASSED';
 EXCEPTION WHEN SQLSTATE 'ZC002' THEN
 IF SQLERRM<>'JOINT_DISPOSABLE_SUBTRANSACTION_PASSED' THEN RAISE; END IF;
 END;
 IF to_regprocedure('public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)') IS NOT NULL
 OR to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NOT NULL
 OR to_regprocedure('public.search_additional_hospital_candidates(uuid,text)') IS NOT NULL
 OR to_regprocedure('public.list_hospital_retirement_reviews()') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='hospitals' AND column_name IN ('retired_at','management_activation_pending'))
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='organization_facility_claims' AND column_name='additional_facility_claim')
 OR md5(pg_get_functiondef('public.review_console_facility_claim(uuid,text,text)'::regprocedure))<>'0dbc5b0677d53b0110bd9fae3cd4e9df'
 OR md5(pg_get_functiondef('public.delete_hospital_by_admin(uuid)'::regprocedure))<>'d39bb9026c50cae34133046ae4cea571'
 THEN RAISE EXCEPTION 'JOINT_ROLLBACK_RESIDUE_ASSERTION'; END IF;
 RAISE EXCEPTION 'IVISIT_HOSPITAL_CD_LINKED_ROLLBACK_PASS';
END $outer$;
