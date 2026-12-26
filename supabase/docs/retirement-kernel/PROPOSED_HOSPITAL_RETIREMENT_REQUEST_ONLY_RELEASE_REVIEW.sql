-- Isolated request-only proposal, alternative to the broader lifecycle draft.
-- No new table/column or hospital mutation. Existing private audit log is the
-- immutable intent ledger; ordinary clinical workflows unaffected.
-- Do not deploy independently until canonical grants and Console journey verified.
BEGIN;
SET LOCAL lock_timeout='5s';
DO $gate$
DECLARE audit_owner name; old_delete oid;
BEGIN
 IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes' THEN
   RAISE EXCEPTION 'REVIEW ONLY: disposable fixture required';
 END IF;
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
CREATE UNIQUE INDEX hospital_retirement_review_resolution_token_idx ON public.admin_audit_log ((details->>'request_id')) WHERE action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn');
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
   IF current_user IS DISTINCT FROM table_owner OR NEW.action NOT IN ('hospital_retirement_review_requested','hospital_retirement_review_declined','hospital_retirement_review_withdrawn') THEN RAISE EXCEPTION 'Reserved retirement event' USING ERRCODE='42501'; END IF;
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
   SELECT CASE WHEN action='hospital_retirement_review_declined' THEN 'declined' ELSE 'withdrawn' END INTO outcome FROM public.admin_audit_log WHERE action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn') AND details->>'request_id'=token::text;
   RETURN jsonb_build_object('state',COALESCE(outcome,'pending'),'request_id',token,'approval_available',false,'idempotent',true);
 END IF;
 IF EXISTS(SELECT 1 FROM public.admin_audit_log r WHERE r.action='hospital_retirement_review_requested' AND r.details->>'hospital_id'=hid::text AND NOT EXISTS(SELECT 1 FROM public.admin_audit_log z WHERE z.action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn') AND z.details->>'request_id'=r.details->>'request_id')) THEN RAISE EXCEPTION 'Existing pending request'; END IF;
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
 SELECT action INTO previous FROM public.admin_audit_log WHERE action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn') AND details->>'request_id'=token::text;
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
 RETURN QUERY SELECT 'hospital_retirement'::text,(r.details->>'request_id')::uuid,(r.details->>'hospital_id')::uuid,h.name,(r.details->>'organization_id')::uuid,r.created_at,r.details->>'reason',false,h.organization_id IS DISTINCT FROM (r.details->>'organization_id')::uuid
 FROM public.admin_audit_log r LEFT JOIN public.hospitals h ON h.id::text=r.details->>'hospital_id'
 WHERE r.action='hospital_retirement_review_requested' AND NOT EXISTS(SELECT 1 FROM public.admin_audit_log z WHERE z.action IN ('hospital_retirement_review_declined','hospital_retirement_review_withdrawn') AND z.details->>'request_id'=r.details->>'request_id')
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
COMMIT;
