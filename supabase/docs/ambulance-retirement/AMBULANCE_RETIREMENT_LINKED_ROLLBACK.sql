-- Exact forced rollback only. Operator must confirm project ref, hashes and pre/post residue.
DO $outer$
BEGIN
 PERFORM set_config('lock_timeout','3000',true);PERFORM set_config('statement_timeout','25000',true);
 IF current_user IS DISTINCT FROM 'postgres'
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.ambulances'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR to_regprocedure('public.retire_ambulance(uuid,timestamptz)') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='ambulances' AND column_name='retired_at')
 OR NOT has_table_privilege('authenticated','public.ambulances','DELETE')
 OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>11
 OR md5(pg_get_functiondef('public.nearby_ambulances(double precision,double precision,integer)'::regprocedure)) IS DISTINCT FROM 'ab42eab9d546431dfb61f33299f4cb92'
 OR md5(pg_get_functiondef('public.ambulance_dispatch_readiness_snapshot(uuid,uuid)'::regprocedure)) IS DISTINCT FROM '5c938761ed79a13002661acd6a432ca8'
 OR md5(pg_get_functiondef('public.staff_ambulance_responder(uuid,uuid)'::regprocedure)) IS DISTINCT FROM 'd68306d08ecbb4ba5b752c9c39862323'
 OR md5(pg_get_functiondef('public.offer_responder_assignment(uuid,uuid,uuid,text)'::regprocedure)) IS DISTINCT FROM '076536b6950554058ed1d61eade586d0' THEN RAISE EXCEPTION 'AMBULANCE_LINKED_CATALOG_CHANGED';END IF;
 BEGIN
  EXECUTE $candidate$-- BEGIN AMBULANCE_RETIREMENT_FENCE
ALTER TABLE public.ambulances ADD COLUMN IF NOT EXISTS retired_at timestamptz;
COMMENT ON COLUMN public.ambulances.retired_at IS 'Permanent retirement marker; status offline alone is reversible. Historical identity retained.';

-- Reserved, immutable retirement receipt. Only the owner-executed command can
-- write the event; ordinary actor/service direct audit mutation cannot forge it.
CREATE OR REPLACE FUNCTION public.guard_ambulance_retirement_audit()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE owner_name name;
BEGIN
  IF TG_OP <> 'INSERT' AND OLD.action='ambulance_retired' THEN
    RAISE EXCEPTION 'AMBULANCE_RETIREMENT_AUDIT_IMMUTABLE' USING ERRCODE='42501';
  END IF;
  IF TG_OP <> 'DELETE' AND NEW.action='ambulance_retired' THEN
    SELECT pg_get_userbyid(relowner) INTO owner_name FROM pg_class WHERE oid=TG_RELID;
    IF TG_OP <> 'INSERT' OR current_user IS DISTINCT FROM owner_name
       OR auth.uid() IS NULL OR NEW.admin_id IS DISTINCT FROM auth.uid()
    THEN RAISE EXCEPTION 'AMBULANCE_RETIREMENT_AUDIT_FORBIDDEN' USING ERRCODE='42501'; END IF;
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_ambulance_retirement_audit() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS guard_ambulance_retirement_audit ON public.admin_audit_log;
CREATE TRIGGER guard_ambulance_retirement_audit BEFORE INSERT OR UPDATE OR DELETE ON public.admin_audit_log
FOR EACH ROW EXECUTE FUNCTION public.guard_ambulance_retirement_audit();

-- Invoker on purpose: SECURITY DEFINER here would hide a direct service-role
-- marker mutation. Owner execution and a matching audit receipt are mandatory.
CREATE OR REPLACE FUNCTION public.guard_ambulance_retirement()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE owner_name name;
BEGIN
  IF TG_OP='DELETE' THEN
    IF OLD.retired_at IS NOT NULL OR OLD.current_call IS NOT NULL OR OLD.profile_id IS NOT NULL
      OR OLD.status IN ('dispatched','on_trip','en_route','on_scene','returning')
      OR EXISTS (SELECT 1 FROM public.emergency_requests WHERE ambulance_id=OLD.id)
      OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE ambulance_id=OLD.id)
      OR EXISTS (SELECT 1 FROM public.ambulance_staff_assignments WHERE ambulance_id=OLD.id)
      OR EXISTS (SELECT 1 FROM public.emergency_status_transitions WHERE request_snapshot->>'ambulance_id'=OLD.id::text)
      OR EXISTS (SELECT 1 FROM public.profiles WHERE lower(assigned_ambulance_id)=OLD.id::text OR assigned_ambulance_id=OLD.display_id)
    THEN RAISE EXCEPTION 'AMBULANCE_HISTORY_PROTECTED' USING ERRCODE='42501'; END IF;
    RETURN OLD;
  END IF;
  IF TG_OP='INSERT' THEN
    IF NEW.retired_at IS NOT NULL THEN RAISE EXCEPTION 'CANNOT_INSERT_RETIRED_AMBULANCE'; END IF;
    RETURN NEW;
  END IF;
  IF OLD.retired_at IS NOT NULL THEN
    IF (to_jsonb(NEW)-'updated_at') IS DISTINCT FROM (to_jsonb(OLD)-'updated_at') THEN
      RAISE EXCEPTION 'AMBULANCE_RETIRED' USING ERRCODE='42501';
    END IF;
    RETURN OLD;
  END IF;
  IF NEW.retired_at IS NOT NULL THEN
    SELECT pg_get_userbyid(relowner) INTO owner_name FROM pg_class WHERE oid=TG_RELID;
    IF current_user IS DISTINCT FROM owner_name OR auth.uid() IS NULL OR NOT EXISTS(
      SELECT 1 FROM public.admin_audit_log WHERE action='ambulance_retired' AND admin_id=auth.uid()
        AND details->>'ambulance_id'=OLD.id::text AND details->>'retired_at'=to_jsonb(NEW.retired_at)#>>'{}')
    THEN RAISE EXCEPTION 'AMBULANCE_RETIREMENT_AUTHORITY_REQUIRED' USING ERRCODE='42501'; END IF;
    IF OLD.current_call IS NOT NULL OR OLD.status NOT IN ('available','offline','maintenance','pending_approval')
      OR NEW.status IS DISTINCT FROM 'offline' OR NEW.profile_id IS NOT NULL OR NEW.current_call IS NOT NULL
      OR NEW.eta IS NOT NULL OR NEW.telemetry_lease_expires_at IS NOT NULL
      OR NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.hospital_id IS DISTINCT FROM OLD.hospital_id
      OR EXISTS (SELECT 1 FROM public.emergency_requests WHERE ambulance_id=OLD.id AND status NOT IN ('completed','cancelled'))
      OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE ambulance_id=OLD.id AND status IN ('offered','accepted','arrived'))
      OR EXISTS (SELECT 1 FROM public.ambulance_staff_assignments WHERE ambulance_id=OLD.id AND status='active')
      OR EXISTS (SELECT 1 FROM public.profiles WHERE lower(assigned_ambulance_id)=OLD.id::text OR assigned_ambulance_id=OLD.display_id)
    THEN RAISE EXCEPTION 'AMBULANCE_RETIREMENT_BLOCKED' USING ERRCODE='23514'; END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_ambulance_retirement() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS zz_guard_ambulance_retirement ON public.ambulances;
CREATE TRIGGER zz_guard_ambulance_retirement BEFORE INSERT OR UPDATE OR DELETE ON public.ambulances
FOR EACH ROW EXECUTE FUNCTION public.guard_ambulance_retirement();

-- Serialize final row associations against retirement's lock. AFTER triggers
-- observe normalized writes, including those introduced by other triggers. Keep
-- existing terminal history unchanged and prohibit reassignment/detachment.
CREATE OR REPLACE FUNCTION public.guard_retired_ambulance_reference()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE v_retired timestamptz; v_check boolean := true;
BEGIN
  IF TG_OP='UPDATE' AND OLD.ambulance_id IS NOT NULL AND NEW.ambulance_id IS DISTINCT FROM OLD.ambulance_id THEN
    SELECT retired_at INTO v_retired FROM public.ambulances WHERE id=OLD.ambulance_id FOR SHARE;
    IF v_retired IS NOT NULL THEN RAISE EXCEPTION 'AMBULANCE_HISTORY_PROTECTED' USING ERRCODE='42501'; END IF;
  END IF;
  IF NEW.ambulance_id IS NULL THEN RETURN NULL; END IF;
  IF TG_OP='UPDATE' AND NEW.ambulance_id IS NOT DISTINCT FROM OLD.ambulance_id THEN
    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NULL; END IF;
    v_check := CASE TG_TABLE_NAME
      WHEN 'emergency_requests' THEN NEW.status NOT IN ('completed','cancelled')
      WHEN 'emergency_responder_assignments' THEN NEW.status IN ('offered','accepted','arrived')
      WHEN 'ambulance_staff_assignments' THEN NEW.status='active'
      ELSE true END;
  END IF;
  IF v_check THEN
    SELECT retired_at INTO v_retired FROM public.ambulances WHERE id=NEW.ambulance_id FOR SHARE;
    IF v_retired IS NOT NULL THEN RAISE EXCEPTION 'AMBULANCE_RETIRED' USING ERRCODE='42501'; END IF;
  END IF;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.guard_retired_ambulance_reference() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_request ON public.emergency_requests;
CREATE TRIGGER zz_guard_retired_ambulance_request AFTER INSERT OR UPDATE
ON public.emergency_requests FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_reference();
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_offer ON public.emergency_responder_assignments;
CREATE TRIGGER zz_guard_retired_ambulance_offer AFTER INSERT OR UPDATE
ON public.emergency_responder_assignments FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_reference();
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_staff ON public.ambulance_staff_assignments;
CREATE TRIGGER zz_guard_retired_ambulance_staff AFTER INSERT OR UPDATE
ON public.ambulance_staff_assignments FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_reference();

-- Legacy profile cache cannot advertise a retired unit. UUID text is
-- case-insensitive, display ID remains exact (case-sensitive canonical key).
CREATE OR REPLACE FUNCTION public.guard_retired_ambulance_profile_link()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE v_unit record;
BEGIN
  IF NEW.assigned_ambulance_id IS NULL THEN RETURN NULL; END IF;
  IF TG_OP='UPDATE' AND NEW.assigned_ambulance_id IS NOT DISTINCT FROM OLD.assigned_ambulance_id THEN RETURN NULL; END IF;
  FOR v_unit IN SELECT retired_at FROM public.ambulances
    WHERE id::text=lower(NEW.assigned_ambulance_id) OR display_id=NEW.assigned_ambulance_id ORDER BY id FOR SHARE
  LOOP
    IF v_unit.retired_at IS NOT NULL THEN RAISE EXCEPTION 'AMBULANCE_RETIRED' USING ERRCODE='42501'; END IF;
  END LOOP;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.guard_retired_ambulance_profile_link() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_profile_link ON public.profiles;
CREATE TRIGGER zz_guard_retired_ambulance_profile_link AFTER INSERT OR UPDATE
ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_profile_link();
-- END AMBULANCE_RETIREMENT_FENCE


-- BEGIN AMBULANCE_RETIREMENT_AUTHORITY
DROP POLICY IF EXISTS "Org Admins delete idle ambulances" ON public.ambulances;
REVOKE DELETE,TRUNCATE ON public.ambulances FROM PUBLIC,anon,authenticated;
REVOKE TRUNCATE ON public.ambulances FROM service_role;
REVOKE TRUNCATE ON public.admin_audit_log FROM PUBLIC,anon,authenticated,service_role;
-- END AMBULANCE_RETIREMENT_AUTHORITY


CREATE OR REPLACE FUNCTION public.nearby_ambulances(user_lat DOUBLE PRECISION, user_lng DOUBLE PRECISION, radius_km INTEGER DEFAULT 50)
RETURNS TABLE (
    id UUID,
    call_sign TEXT,
    latitude DOUBLE PRECISION,
    longitude DOUBLE PRECISION,
    distance DOUBLE PRECISION,
    status TEXT,
    display_id TEXT
) AS $$
DECLARE
    v_user_location GEOMETRY;
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_global_scope BOOLEAN := false;
    v_radius_km INTEGER := LEAST(100, GREATEST(1, COALESCE(radius_km, 50)));
BEGIN
    IF user_lat IS NULL OR user_lng IS NULL
       OR user_lat < -90 OR user_lat > 90
       OR user_lng < -180 OR user_lng > 180 THEN
        RAISE EXCEPTION 'A valid dispatch location is required';
    END IF;

    IF v_is_service_role THEN
        v_global_scope := true;
    ELSE
        SELECT profile.role, profile.organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles profile
        WHERE profile.id = auth.uid();

        IF v_actor_role = 'admin' THEN
            v_global_scope := true;
        ELSIF v_actor_role IN ('org_admin', 'dispatcher') AND v_actor_org_id IS NOT NULL THEN
            v_global_scope := false;
        ELSE
            RAISE EXCEPTION 'Unauthorized: dispatch fleet scope is unavailable';
        END IF;
    END IF;

    v_user_location := ST_SetSRID(ST_MakePoint(user_lng, user_lat), 4326);

    RETURN QUERY
    SELECT 
        a.id, a.call_sign, 
        ST_Y(a.location::geometry) as latitude,
        ST_X(a.location::geometry) as longitude,
        ST_Distance(a.location::geography, v_user_location::geography) / 1000 AS distance,
        a.status, a.display_id
    FROM public.ambulances a
    WHERE a.location IS NOT NULL 
      AND a.status = 'available'
      AND a.retired_at IS NULL
      AND COALESCE(
          (public.ambulance_dispatch_readiness_snapshot(a.id, NULL)->>'ready')::BOOLEAN,
          false
      )
      AND ST_DWithin(a.location::geography, v_user_location::geography, v_radius_km * 1000)
      AND (
          v_global_scope
          OR a.organization_id = v_actor_org_id
          OR (
              a.organization_id IS NULL
              AND a.hospital_id IN (
                  SELECT hospital.id
                  FROM public.hospitals hospital
                  WHERE hospital.organization_id = v_actor_org_id
              )
          )
      )
    ORDER BY distance ASC;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public;

CREATE OR REPLACE FUNCTION public.ambulance_dispatch_readiness_snapshot(
    p_ambulance_id UUID,
    p_request_id UUID DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_ambulance RECORD;
    v_request RECORD;
    v_ambulance_org_id UUID;
    v_request_org_id UUID;
    v_request_dispatch_org_id UUID;
    v_status_ready BOOLEAN := FALSE;
    v_staffed BOOLEAN := FALSE;
    v_responder_eligible BOOLEAN := FALSE;
    v_organization_match BOOLEAN := FALSE;
    v_organization_ready BOOLEAN := FALSE;
    v_facility_ready BOOLEAN := FALSE;
    v_located BOOLEAN := FALSE;
    v_telemetry_fresh BOOLEAN := FALSE;
    v_type_supported BOOLEAN := FALSE;
    v_no_conflicting_call BOOLEAN := FALSE;
    v_ambulance_type_key TEXT;
    v_requested_type_key TEXT;
    v_reasons JSONB := '[]'::JSONB;
BEGIN
    SELECT
        a.*,
        p.role AS responder_role,
        p.provider_type AS responder_provider_type,
        p.organization_id AS responder_org_id,
        p.onboarding_status AS responder_onboarding_status,
        staffing.id AS active_staffing_id,
        organization.verification_status AS organization_verification_status,
        organization.is_active AS organization_is_active,
        organization.organization_type AS organization_type,
        hospital.dispatch_eligible AS facility_dispatch_eligible,
        COALESCE(a.organization_id, hospital.organization_id) AS resolved_org_id
    INTO v_ambulance
    FROM public.ambulances a
    LEFT JOIN public.profiles p ON p.id = a.profile_id
    LEFT JOIN public.hospitals hospital ON hospital.id = a.hospital_id
    LEFT JOIN public.organizations organization
      ON organization.id = COALESCE(a.organization_id, hospital.organization_id)
    LEFT JOIN public.ambulance_staff_assignments staffing
      ON staffing.ambulance_id = a.id
     AND staffing.responder_id = a.profile_id
     AND staffing.status = 'active'
     AND staffing.starts_at <= NOW()
     AND (staffing.ends_at IS NULL OR staffing.ends_at > NOW())
    WHERE a.id = p_ambulance_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'ready', false,
            'ambulance_id', p_ambulance_id,
            'request_id', p_request_id,
            'reasons', jsonb_build_array('ambulance_not_found')
        );
    END IF;

    v_ambulance_org_id := v_ambulance.resolved_org_id;

    IF p_request_id IS NOT NULL THEN
        SELECT
            er.id,
            er.status,
            er.service_type,
            er.ambulance_type,
            er.ambulance_id,
            er.current_responder_assignment_id,
            er.dispatch_organization_id,
            hospital.dispatch_eligible AS destination_dispatch_eligible,
            hospital.organization_id AS resolved_org_id
        INTO v_request
        FROM public.emergency_requests er
        LEFT JOIN public.hospitals hospital ON hospital.id = er.hospital_id
        WHERE er.id = p_request_id;

        IF NOT FOUND THEN
            RETURN jsonb_build_object(
                'ready', false,
                'ambulance_id', p_ambulance_id,
                'request_id', p_request_id,
                'reasons', jsonb_build_array('request_not_found')
            );
        END IF;
        v_request_org_id := v_request.resolved_org_id;
    END IF;

    v_status_ready := LOWER(COALESCE(v_ambulance.status, '')) = 'available'
        OR (
            p_request_id IS NOT NULL
            AND v_ambulance.current_call = p_request_id
            AND LOWER(COALESCE(v_ambulance.status, '')) IN ('dispatched', 'on_trip')
        );
    v_status_ready := v_status_ready AND v_ambulance.retired_at IS NULL;
    IF v_ambulance.retired_at IS NOT NULL THEN v_reasons := v_reasons || jsonb_build_array('ambulance_retired'); END IF;
    v_staffed := v_ambulance.profile_id IS NOT NULL
        AND v_ambulance.active_staffing_id IS NOT NULL;
    v_responder_eligible := v_staffed
        AND v_ambulance.responder_role = 'provider'
        AND v_ambulance.responder_provider_type = 'driver'
        AND v_ambulance.responder_onboarding_status IN ('complete', 'skipped')
        AND v_ambulance.responder_org_id IS NOT DISTINCT FROM v_ambulance_org_id;
    v_organization_ready := COALESCE(v_ambulance.organization_is_active, false)
        AND v_ambulance.organization_verification_status = 'verified';
    v_facility_ready := (
            v_ambulance.hospital_id IS NULL
            AND v_ambulance.organization_type = 'ambulance_service'
        )
        OR COALESCE(v_ambulance.facility_dispatch_eligible, false);
    v_ambulance_type_key := NULLIF(
        BTRIM(
            REGEXP_REPLACE(
                LOWER(BTRIM(COALESCE(v_ambulance.type, ''))),
                '[^a-z0-9]+',
                '_',
                'g'
            ),
            '_'
        ),
        ''
    );
    v_ambulance_type_key := CASE
        WHEN v_ambulance_type_key ~ '(^|_)(critical|icu|cct|intensive)(_|$)' THEN 'critical'
        WHEN v_ambulance_type_key ~ '(^|_)(advanced|als|cardiac)(_|$)' THEN 'advanced'
        WHEN v_ambulance_type_key ~ '(^|_)(ambulance|basic|standard|bls)(_|$)' THEN 'basic'
        ELSE v_ambulance_type_key
    END;
    IF p_request_id IS NULL THEN
        v_organization_match := true;
        v_type_supported := true;
    ELSE
        v_facility_ready := v_facility_ready
            AND COALESCE(v_request.destination_dispatch_eligible, false);
        v_organization_match := (
            v_ambulance_org_id IS NOT NULL
            AND COALESCE(
                v_request.dispatch_organization_id,
                v_request_org_id
            ) = v_ambulance_org_id
        );
        -- Pricing and older App builds use tier aliases while fleet rows use
        -- equipment codes. A legacy generic "ambulance" request has no
        -- equipment minimum; specific tiers still compare by semantic class.
        v_requested_type_key := NULLIF(
            BTRIM(
                REGEXP_REPLACE(
                    LOWER(BTRIM(COALESCE(v_request.ambulance_type, ''))),
                    '[^a-z0-9]+',
                    '_',
                    'g'
                ),
                '_'
            ),
            ''
        );
        v_requested_type_key := CASE
            WHEN v_requested_type_key ~ '(^|_)(critical|icu|cct|intensive)(_|$)' THEN 'critical'
            WHEN v_requested_type_key ~ '(^|_)(advanced|als|cardiac)(_|$)' THEN 'advanced'
            WHEN v_requested_type_key ~ '(^|_)(ambulance|basic|standard|bls)(_|$)' THEN 'basic'
            ELSE v_requested_type_key
        END;
        v_type_supported := v_request.service_type = 'ambulance'
            AND v_ambulance_type_key IS NOT NULL
            AND (
                v_requested_type_key IS NULL
                OR LOWER(BTRIM(COALESCE(v_request.ambulance_type, ''))) = 'ambulance'
                OR v_requested_type_key = v_ambulance_type_key
            );
    END IF;
    v_located := v_ambulance.location IS NOT NULL;
    v_telemetry_fresh := v_ambulance.location_received_at IS NOT NULL
        AND v_ambulance.telemetry_lease_expires_at > NOW();
    v_no_conflicting_call := v_ambulance.current_call IS NULL
        OR (p_request_id IS NOT NULL AND v_ambulance.current_call = p_request_id);

    IF NOT v_status_ready THEN v_reasons := v_reasons || jsonb_build_array('status_not_available'); END IF;
    IF NOT v_staffed THEN v_reasons := v_reasons || jsonb_build_array('responder_not_linked'); END IF;
    IF NOT v_responder_eligible THEN v_reasons := v_reasons || jsonb_build_array('responder_not_eligible'); END IF;
    IF NOT v_organization_ready THEN v_reasons := v_reasons || jsonb_build_array('organization_not_ready'); END IF;
    IF NOT v_facility_ready THEN v_reasons := v_reasons || jsonb_build_array('facility_not_dispatch_eligible'); END IF;
    IF NOT v_organization_match THEN v_reasons := v_reasons || jsonb_build_array('organization_mismatch'); END IF;
    IF NOT v_located THEN v_reasons := v_reasons || jsonb_build_array('location_missing'); END IF;
    IF NOT v_telemetry_fresh THEN v_reasons := v_reasons || jsonb_build_array('telemetry_stale'); END IF;
    IF NOT v_type_supported THEN v_reasons := v_reasons || jsonb_build_array('type_not_supported'); END IF;
    IF NOT v_no_conflicting_call THEN v_reasons := v_reasons || jsonb_build_array('conflicting_call'); END IF;

    RETURN jsonb_build_object(
        'ready', v_status_ready
            AND v_staffed
            AND v_responder_eligible
            AND v_organization_ready
            AND v_facility_ready
            AND v_organization_match
            AND v_located
            AND v_telemetry_fresh
            AND v_type_supported
            AND v_no_conflicting_call,
        'ambulance_id', p_ambulance_id,
        'request_id', p_request_id,
        'responder_id', v_ambulance.profile_id,
        'organization_id', v_ambulance_org_id,
        'status_ready', v_status_ready,
        'staffed', v_staffed,
        'responder_eligible', v_responder_eligible,
        'organization_ready', v_organization_ready,
        'facility_ready', v_facility_ready,
        'organization_match', v_organization_match,
        'located', v_located,
        'telemetry_fresh', v_telemetry_fresh,
        'type_supported', v_type_supported,
        'no_conflicting_call', v_no_conflicting_call,
        'location_received_at', v_ambulance.location_received_at,
        'telemetry_lease_expires_at', v_ambulance.telemetry_lease_expires_at,
        'reasons', v_reasons
    );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.staff_ambulance_responder(
    p_ambulance_id UUID,
    p_responder_id UUID
)
RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_ambulance RECORD;
    v_responder RECORD;
    v_existing_ambulance_id UUID;
    v_active_staffing public.ambulance_staff_assignments%ROWTYPE;
    v_staffing_id UUID;
BEGIN
    IF p_ambulance_id IS NULL OR p_responder_id IS NULL THEN
        RAISE EXCEPTION 'ambulance id and responder id are required';
    END IF;

    SELECT role, organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = v_actor_id;

    IF NOT v_is_service_role
       AND (v_actor_id IS NULL OR v_actor_role NOT IN ('admin', 'org_admin')) THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    SELECT a.*, COALESCE(a.organization_id, hospital.organization_id) AS resolved_org_id
    INTO v_ambulance
    FROM public.ambulances a
    LEFT JOIN public.hospitals hospital ON hospital.id = a.hospital_id
    WHERE a.id = p_ambulance_id
    FOR UPDATE OF a;

    IF NOT FOUND THEN RAISE EXCEPTION 'Ambulance not found'; END IF;

    IF NOT v_is_service_role
       AND v_actor_role = 'org_admin'
       AND (v_actor_org_id IS NULL OR v_ambulance.resolved_org_id IS DISTINCT FROM v_actor_org_id) THEN
        RAISE EXCEPTION 'Unauthorized: ambulance outside actor organization';
    END IF;

    IF v_ambulance.retired_at IS NOT NULL THEN RAISE EXCEPTION 'AMBULANCE_RETIRED' USING ERRCODE='42501'; END IF;

    IF v_ambulance.current_call IS NOT NULL
       OR LOWER(COALESCE(v_ambulance.status, '')) IN ('dispatched', 'on_trip', 'en_route', 'on_scene') THEN
        RAISE EXCEPTION 'Cannot change responder while ambulance has an active call';
    END IF;

    SELECT id, role, provider_type, organization_id, onboarding_status
    INTO v_responder
    FROM public.profiles
    WHERE id = p_responder_id
    FOR UPDATE;

    IF NOT FOUND
       OR v_responder.role <> 'provider'
       OR v_responder.provider_type <> 'driver'
       OR v_responder.onboarding_status NOT IN ('complete', 'skipped')
       OR v_responder.organization_id IS DISTINCT FROM v_ambulance.resolved_org_id THEN
        RAISE EXCEPTION 'Responder is not an eligible driver for this organization';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.organizations organization
        WHERE organization.id = v_ambulance.resolved_org_id
          AND organization.is_active = true
          AND organization.verification_status = 'verified'
    ) THEN
        RAISE EXCEPTION 'Organization is not dispatch ready';
    END IF;

    SELECT staffing.*
    INTO v_active_staffing
    FROM public.ambulance_staff_assignments staffing
    WHERE staffing.responder_id = p_responder_id
      AND staffing.status = 'active'
    FOR UPDATE;

    IF FOUND AND v_active_staffing.ambulance_id = p_ambulance_id THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_staffed', true,
            'staffing_id', v_active_staffing.id,
            'ambulance_id', p_ambulance_id,
            'responder_id', p_responder_id
        );
    END IF;

    v_existing_ambulance_id := CASE
        WHEN v_active_staffing.id IS NULL THEN NULL
        ELSE v_active_staffing.ambulance_id
    END;

    IF v_existing_ambulance_id IS NOT NULL THEN
        RAISE EXCEPTION 'Responder is already linked to another ambulance';
    END IF;

    UPDATE public.ambulance_staff_assignments
    SET status = 'ended',
        ends_at = COALESCE(ends_at, NOW()),
        ended_by = v_actor_id,
        end_reason = 'replaced_by_staffing_command',
        updated_at = NOW()
    WHERE ambulance_id = p_ambulance_id
      AND status = 'active';

    INSERT INTO public.ambulance_staff_assignments (
        ambulance_id,
        responder_id,
        organization_id,
        duty_role,
        status,
        assigned_by,
        metadata
    ) VALUES (
        p_ambulance_id,
        p_responder_id,
        v_ambulance.resolved_org_id,
        'driver',
        'active',
        v_actor_id,
        jsonb_build_object('source', 'staff_ambulance_responder')
    )
    RETURNING id INTO v_staffing_id;

    UPDATE public.ambulances
    SET profile_id = p_responder_id,
        organization_id = COALESCE(organization_id, v_ambulance.resolved_org_id),
        updated_at = NOW()
    WHERE id = p_ambulance_id;

    INSERT INTO public.admin_audit_log (admin_id, action, details)
    VALUES (
        v_actor_id,
        'staff_ambulance_responder',
        jsonb_build_object(
            'ambulance_id', p_ambulance_id,
            'responder_id', p_responder_id,
            'organization_id', v_ambulance.resolved_org_id,
            'actor_role', CASE WHEN v_is_service_role THEN 'service_role' ELSE v_actor_role END
        )
    );

    PERFORM public.emit_canonical_notification(
        p_event_key => 'ambulance_staffing:' || v_staffing_id::TEXT || ':assigned',
        p_recipient_user_id => p_responder_id,
        p_type => 'system',
        p_title => 'Ambulance assignment updated',
        p_message => 'You are now assigned to ' || COALESCE(
            NULLIF(BTRIM(v_ambulance.call_sign), ''),
            NULLIF(BTRIM(v_ambulance.vehicle_number), ''),
            'an ambulance'
        ) || '.',
        p_priority => 'high',
        p_action_type => 'view_driver_assignment',
        p_target_id => p_ambulance_id,
        p_action_data => jsonb_build_object(
            'id', p_ambulance_id,
            'ambulanceId', p_ambulance_id,
            'staffingId', v_staffing_id
        ),
        p_metadata => jsonb_build_object(
            'eventName', 'ambulance_staffing.assigned',
            'ambulanceId', p_ambulance_id,
            'staffingId', v_staffing_id,
            'organizationId', v_ambulance.resolved_org_id
        ),
        p_icon => 'car-outline',
        p_color => 'info'
    );

    RETURN jsonb_build_object(
        'success', true,
        'staffing_id', v_staffing_id,
        'ambulance_id', p_ambulance_id,
        'responder_id', p_responder_id
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.offer_responder_assignment(
    p_request_id UUID,
    p_ambulance_id UUID,
    p_offered_by UUID DEFAULT auth.uid(),
    p_source TEXT DEFAULT 'dispatch'
)
RETURNS JSONB AS $$
DECLARE
    v_request RECORD;
    v_ambulance RECORD;
    v_payment_state JSONB;
    v_readiness JSONB;
    v_assignment_id UUID;
    v_current_assignment public.emergency_responder_assignments%ROWTYPE;
BEGIN
    SELECT
        request.*,
        hospital.organization_id AS resolved_org_id
    INTO v_request
    FROM public.emergency_requests request
    LEFT JOIN public.hospitals hospital ON hospital.id = request.hospital_id
    WHERE request.id = p_request_id
    FOR UPDATE OF request;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Emergency request not found', 'code', 'REQUEST_NOT_FOUND');
    END IF;

    IF public.canonicalize_emergency_status(v_request.status, v_request.status) <> 'in_progress' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Request is not awaiting responder acceptance',
            'code', 'REQUEST_NOT_DISPATCHABLE',
            'request_status', v_request.status
        );
    END IF;

    v_payment_state := public.emergency_dispatch_payment_snapshot(p_request_id);
    IF COALESCE((v_payment_state->>'ready')::BOOLEAN, false) = false THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Emergency payment is not ready for dispatch',
            'code', 'PAYMENT_NOT_CONFIRMED',
            'payment', v_payment_state
        );
    END IF;

    SELECT a.*, COALESCE(a.organization_id, hospital.organization_id) AS resolved_org_id
    INTO v_ambulance
    FROM public.ambulances a
    LEFT JOIN public.hospitals hospital ON hospital.id = a.hospital_id
    WHERE a.id = p_ambulance_id
    FOR UPDATE OF a;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Ambulance not found', 'code', 'AMBULANCE_NOT_FOUND');
    END IF;

    IF v_ambulance.retired_at IS NOT NULL THEN RETURN jsonb_build_object('success',false,'error','Ambulance retired','code','AMBULANCE_RETIRED'); END IF;

    IF v_request.current_responder_assignment_id IS NOT NULL THEN
        SELECT assignment.*
        INTO v_current_assignment
        FROM public.emergency_responder_assignments assignment
        WHERE assignment.id = v_request.current_responder_assignment_id
          AND assignment.emergency_request_id = p_request_id
        FOR UPDATE;

        IF FOUND AND v_current_assignment.ambulance_id = p_ambulance_id THEN
            IF v_current_assignment.status = 'offered'
               AND v_current_assignment.offer_expires_at > NOW() THEN
                RETURN jsonb_build_object(
                    'success', true,
                    'already_offered', true,
                    'assignment_id', v_current_assignment.id,
                    'ambulance_id', p_ambulance_id,
                    'responder_id', v_current_assignment.responder_id,
                    'offer_expires_at', v_current_assignment.offer_expires_at,
                    'request_status', v_request.status,
                    'assignment_status', v_current_assignment.status
                );
            END IF;

            IF v_current_assignment.status IN ('accepted', 'arrived') THEN
                RETURN jsonb_build_object(
                    'success', true,
                    'already_active', true,
                    'assignment_id', v_current_assignment.id,
                    'ambulance_id', p_ambulance_id,
                    'responder_id', v_current_assignment.responder_id,
                    'request_status', v_request.status,
                    'assignment_status', v_current_assignment.status
                );
            END IF;

            IF v_current_assignment.status = 'offered'
               AND v_current_assignment.offer_expires_at <= NOW() THEN
                RETURN public.release_current_responder_assignment(
                    p_request_id,
                    'released',
                    'responder_offer_expired',
                    p_offered_by,
                    'automation'
                ) || jsonb_build_object('code', 'OFFER_EXPIRED_REQUEUED');
            END IF;
        ELSIF FOUND AND v_current_assignment.status <> 'offered' THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'An accepted responder assignment cannot be replaced by an offer',
                'code', 'ACTIVE_ASSIGNMENT_EXISTS',
                'assignment_id', v_current_assignment.id
            );
        END IF;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.emergency_responder_assignments assignment
        WHERE assignment.emergency_request_id = p_request_id
          AND assignment.ambulance_id = p_ambulance_id
          AND assignment.status IN ('declined', 'released')
    ) THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'This responder was already released from the request',
            'code', 'RESPONDER_PREVIOUSLY_RELEASED'
        );
    END IF;

    v_readiness := public.ambulance_dispatch_readiness_snapshot(p_ambulance_id, p_request_id);
    IF COALESCE((v_readiness->>'ready')::BOOLEAN, false) = false THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Ambulance is not dispatch ready',
            'code', 'AMBULANCE_NOT_READY',
            'readiness', v_readiness
        );
    END IF;

    IF v_request.current_responder_assignment_id IS NOT NULL THEN
        UPDATE public.emergency_responder_assignments
        SET status = 'released',
            decline_reason = 'replaced_by_dispatch',
            ended_at = NOW(),
            metadata = metadata || jsonb_build_object('replacement_ambulance_id', p_ambulance_id)
        WHERE id = v_request.current_responder_assignment_id
          AND status = 'offered';

        UPDATE public.ambulances
        SET status = 'available',
            current_call = NULL,
            eta = NULL,
            updated_at = NOW()
        WHERE id = v_request.ambulance_id
          AND current_call = p_request_id;
    END IF;

    v_assignment_id := gen_random_uuid();
    INSERT INTO public.emergency_responder_assignments (
        id,
        emergency_request_id,
        ambulance_id,
        responder_id,
        organization_id,
        status,
        offered_by,
        metadata
    ) VALUES (
        v_assignment_id,
        p_request_id,
        p_ambulance_id,
        v_ambulance.profile_id,
        v_ambulance.resolved_org_id,
        'offered',
        p_offered_by,
        jsonb_build_object('source', COALESCE(NULLIF(BTRIM(p_source), ''), 'dispatch'))
    );

    UPDATE public.ambulances
    SET status = 'dispatched',
        current_call = p_request_id,
        updated_at = NOW()
    WHERE id = p_ambulance_id;

    UPDATE public.emergency_requests request
    SET ambulance_id = p_ambulance_id,
        dispatch_organization_id = v_ambulance.resolved_org_id,
        current_responder_assignment_id = v_assignment_id,
        updated_at = NOW()
    WHERE request.id = p_request_id;

    PERFORM public.emit_canonical_notification(
        p_event_key => 'emergency_request:' || p_request_id::TEXT
            || ':assignment:' || v_assignment_id::TEXT || ':offered',
        p_recipient_user_id => v_ambulance.profile_id,
        p_type => 'emergency',
        p_title => 'New emergency offer',
        p_message => 'An emergency request is waiting for your response.',
        p_priority => 'urgent',
        p_action_type => 'respond_emergency_offer',
        p_target_id => p_request_id,
        p_action_data => jsonb_build_object(
            'id', p_request_id,
            'requestId', p_request_id,
            'assignmentId', v_assignment_id
        ),
        p_metadata => jsonb_build_object(
            'eventName', 'emergency_assignment.offered',
            'requestId', p_request_id,
            'assignmentId', v_assignment_id,
            'ambulanceId', p_ambulance_id
        ),
        p_icon => 'alert-circle-outline',
        p_color => 'warning'
    );

    RETURN jsonb_build_object(
        'success', true,
        'assignment_id', v_assignment_id,
        'ambulance_id', p_ambulance_id,
        'responder_id', v_ambulance.profile_id,
        'request_status', 'in_progress',
        'assignment_status', 'offered'
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- BEGIN AMBULANCE_RETIREMENT_COMMAND
CREATE OR REPLACE FUNCTION public.retire_ambulance(p_ambulance_id uuid, p_expected_updated_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_actor_org uuid; v_onboarding text; v_unit public.ambulances%ROWTYPE;
  v_station_org uuid; v_org uuid; v_at timestamptz; v_drivers uuid[]; v_driver uuid; v_staff_count int;
BEGIN
  IF v_actor IS NULL OR p_ambulance_id IS NULL OR p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION 'AMBULANCE_RETIREMENT_AUTH_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF current_setting('transaction_isolation')<>'read committed' THEN
    RAISE EXCEPTION 'AMBULANCE_RETIREMENT_REQUIRES_FRESH_TRANSACTION' USING ERRCODE='40001';
  END IF;
  SELECT role,organization_id,onboarding_status INTO v_role,v_actor_org,v_onboarding FROM public.profiles WHERE id=v_actor FOR SHARE NOWAIT;
  IF v_role IS NULL OR v_role NOT IN ('admin','org_admin') THEN RAISE EXCEPTION 'Unauthorized' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_unit FROM public.ambulances WHERE id=p_ambulance_id FOR UPDATE NOWAIT;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ambulance not found' USING ERRCODE='P0002'; END IF;
  IF v_unit.hospital_id IS NOT NULL THEN
    SELECT organization_id INTO v_station_org FROM public.hospitals WHERE id=v_unit.hospital_id FOR SHARE NOWAIT;
    IF NOT FOUND OR (v_unit.organization_id IS NOT NULL AND v_unit.organization_id IS DISTINCT FROM v_station_org) THEN
      RAISE EXCEPTION 'AMBULANCE_OWNERSHIP_CONFLICT' USING ERRCODE='42501';
    END IF;
  END IF;
  v_org := COALESCE(v_unit.organization_id,v_station_org);
  IF v_org IS NULL OR (v_role='org_admin' AND (v_actor_org IS DISTINCT FROM v_org OR v_onboarding IS DISTINCT FROM 'complete')) THEN
    RAISE EXCEPTION 'Unauthorized: ambulance outside actor organization' USING ERRCODE='42501';
  END IF;
  PERFORM 1 FROM public.organizations WHERE id=v_org AND
    (v_role='admin' OR (is_active IS TRUE AND verification_status='verified')) FOR SHARE NOWAIT;
  IF NOT FOUND THEN RAISE EXCEPTION 'AMBULANCE_ORGANIZATION_UNAVAILABLE' USING ERRCODE='42501'; END IF;
  IF v_unit.retired_at IS NOT NULL THEN
    RETURN jsonb_build_object('success',true,'already_retired',true,'ambulance_id',v_unit.id,'retired_at',v_unit.retired_at,'status',v_unit.status,'updated_at',v_unit.updated_at);
  END IF;
  IF v_unit.updated_at IS DISTINCT FROM p_expected_updated_at THEN RAISE EXCEPTION 'AMBULANCE_CHANGED_REVIEW_AGAIN' USING ERRCODE='40001'; END IF;
  IF v_unit.current_call IS NOT NULL OR v_unit.status NOT IN ('available','offline','maintenance','pending_approval')
    OR EXISTS (SELECT 1 FROM public.emergency_requests WHERE ambulance_id=v_unit.id AND status NOT IN ('completed','cancelled'))
    OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE ambulance_id=v_unit.id AND status IN ('offered','accepted','arrived'))
  THEN RAISE EXCEPTION 'AMBULANCE_RETIREMENT_BLOCKED' USING ERRCODE='23514'; END IF;
  -- Lock and validate driver/cache scope without changing unrelated profiles.
  -- Fail closed for inconsistent legacy links; do not silently free a foreign
  -- driver or tell a driver whose other active assignment is still authoritative.
  SELECT array_agg(DISTINCT driver ORDER BY driver) INTO v_drivers FROM (
    SELECT v_unit.profile_id AS driver WHERE v_unit.profile_id IS NOT NULL
    UNION ALL SELECT responder_id FROM public.ambulance_staff_assignments WHERE ambulance_id=v_unit.id AND status='active'
    UNION ALL SELECT id FROM public.profiles WHERE lower(assigned_ambulance_id)=v_unit.id::text OR assigned_ambulance_id=v_unit.display_id
  ) d;
  PERFORM 1 FROM public.profiles WHERE id=ANY(COALESCE(v_drivers,ARRAY[]::uuid[])) ORDER BY id FOR UPDATE NOWAIT;
  IF EXISTS(SELECT 1 FROM public.profiles WHERE id=ANY(COALESCE(v_drivers,ARRAY[]::uuid[]))
    AND (organization_id IS DISTINCT FROM v_org OR role IS DISTINCT FROM 'provider' OR provider_type IS DISTINCT FROM 'driver'))
    OR EXISTS(SELECT 1 FROM public.ambulance_staff_assignments WHERE ambulance_id=v_unit.id AND status='active' AND organization_id IS DISTINCT FROM v_org)
    OR EXISTS(SELECT 1 FROM public.ambulance_staff_assignments WHERE ambulance_id<>v_unit.id AND status='active' AND responder_id=ANY(COALESCE(v_drivers,ARRAY[]::uuid[])))
    OR EXISTS(SELECT 1 FROM public.ambulances WHERE id<>v_unit.id AND retired_at IS NULL AND profile_id=ANY(COALESCE(v_drivers,ARRAY[]::uuid[])))
  THEN RAISE EXCEPTION 'AMBULANCE_STAFFING_SCOPE_CONFLICT' USING ERRCODE='42501'; END IF;
  PERFORM 1 FROM public.ambulance_staff_assignments WHERE ambulance_id=v_unit.id AND status='active' ORDER BY id FOR UPDATE NOWAIT;
  v_at := clock_timestamp();
  UPDATE public.ambulance_staff_assignments SET
    status=CASE WHEN starts_at>=v_at THEN 'cancelled' ELSE 'ended' END,
    ends_at=CASE WHEN starts_at>=v_at THEN ends_at ELSE LEAST(COALESCE(ends_at,v_at),v_at) END,
    ended_by=v_actor,end_reason='ambulance_retired',updated_at=v_at
  WHERE ambulance_id=v_unit.id AND status='active';
  GET DIAGNOSTICS v_staff_count=ROW_COUNT;
  UPDATE public.profiles SET assigned_ambulance_id=NULL
    WHERE id=ANY(COALESCE(v_drivers,ARRAY[]::uuid[]))
      AND (lower(assigned_ambulance_id)=v_unit.id::text OR assigned_ambulance_id=v_unit.display_id);
  -- Atomic receipt before marker: marker trigger checks exact owner, actor,
  -- unit, and timestamp. A later error rolls back the entire command.
  INSERT INTO public.admin_audit_log(admin_id,action,details)
    VALUES(v_actor,'ambulance_retired',jsonb_build_object('ambulance_id',v_unit.id,'organization_id',v_org,'station_id',v_unit.hospital_id,'retired_at',v_at,'released_driver_ids',COALESCE(to_jsonb(v_drivers),'[]'::jsonb),'ended_staffing_count',v_staff_count));
  UPDATE public.ambulances SET retired_at=v_at,status='offline',profile_id=NULL,
    current_call=NULL,eta=NULL,telemetry_lease_expires_at=NULL,updated_at=v_at
  WHERE id=v_unit.id RETURNING * INTO v_unit;
  FOREACH v_driver IN ARRAY COALESCE(v_drivers,ARRAY[]::uuid[]) LOOP
    PERFORM public.emit_canonical_notification(
      p_event_key=>'ambulance_retirement:'||v_unit.id::text||':'||v_driver::text,
      p_recipient_user_id=>v_driver,p_type=>'system',p_title=>'Ambulance retired',
      p_message=>COALESCE(NULLIF(btrim(v_unit.call_sign),''),'Your ambulance')||' was removed from service. Your assignment has ended.',
      p_priority=>'normal',p_metadata=>jsonb_build_object('eventName','ambulance_staffing.retired','ambulanceId',v_unit.id,'organizationId',v_org),
      p_icon=>'car-outline',p_color=>'info');
  END LOOP;
  RETURN jsonb_build_object('success',true,'already_retired',false,'ambulance_id',v_unit.id,'retired_at',v_unit.retired_at,'status',v_unit.status,'updated_at',v_unit.updated_at,'released_staffing_count',v_staff_count);
END $$;
REVOKE ALL ON FUNCTION public.retire_ambulance(uuid,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.retire_ambulance(uuid,timestamptz) TO authenticated;
-- END AMBULANCE_RETIREMENT_COMMAND

$candidate$;
  IF NOT has_function_privilege('authenticated','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
   OR has_function_privilege('anon','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
   OR has_function_privilege('service_role','public.retire_ambulance(uuid,timestamptz)','EXECUTE')
   OR has_table_privilege('authenticated','public.ambulances','DELETE') OR has_table_privilege('anon','public.ambulances','DELETE')
   OR has_table_privilege('service_role','public.ambulances','TRUNCATE') THEN RAISE EXCEPTION 'AMBULANCE_LINKED_GRANTS';END IF;
  EXECUTE $payload$DO $fixture$
DECLARE a uuid:='74e19f19-de50-f7f8-f000-61abbdd9d613'::uuid; other_actor uuid:='4fa6aa48-fc1c-893e-7ada-99c57e7dddcc'::uuid; platform uuid:='c5534958-2d1b-3ab3-538f-364873eb7a7f'::uuid; driver uuid:='cbc0f057-59ab-4462-cda8-d9c4d6e85997'::uuid; patient uuid:='851e603b-4b33-2b8d-03a5-eb8c78b792d8'::uuid;
 o uuid:='6a11c241-ac0a-77fc-4c13-58e31dc769ff'::uuid; other_org uuid:='6f680073-bd16-b687-9681-269624b575e4'::uuid; h uuid:='5a858f39-d2d3-8df7-a9d0-418a94fd9a17'::uuid; u uuid:='201c518b-e07e-9a70-8a2c-965684971246'::uuid; active_unit uuid:='059987a8-3ebe-c0b5-0ef9-f3a82aef2447'::uuid;
 hist uuid:='867db14d-406e-cd2f-ef9d-ee0d58501bd0'::uuid; active_req uuid:='1c0d4941-0821-246a-0543-0e866efbe1e5'::uuid; assignment uuid:='3f1685a5-19f1-99bd-0a10-832f9e47a24b'::uuid;
 r jsonb; expected timestamptz; staff uuid; caught boolean;
BEGIN
 INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
 SELECT x,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',x::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false FROM unnest(ARRAY[a,other_actor,platform,driver,patient]) x;
 INSERT INTO public.organizations(id,name,organization_type,verification_status,is_active) VALUES(o,'Disposable ambulance org ecaafa9c-c9d1-4cac-8318-5f8ceaf98181','hospital','verified',true),(other_org,'Disposable other ecaafa9c-c9d1-4cac-8318-5f8ceaf98181','ambulance_service','verified',true);
 UPDATE public.profiles SET role='org_admin',organization_id=o,onboarding_status='complete' WHERE id=a;
 UPDATE public.profiles SET role='org_admin',organization_id=other_org,onboarding_status='complete' WHERE id=other_actor;
 UPDATE public.profiles SET role='admin',onboarding_status='complete' WHERE id=platform;
 UPDATE public.profiles SET role='provider',provider_type='driver',organization_id=o,onboarding_status='complete' WHERE id=driver;
 UPDATE public.profiles SET role='patient',onboarding_status='complete' WHERE id=patient;
 INSERT INTO public.hospitals(id,name,address,organization_id) VALUES(h,'Disposable fleet station ecaafa9c-c9d1-4cac-8318-5f8ceaf98181','Synthetic address ecaafa9c-c9d1-4cac-8318-5f8ceaf98181',o);
 INSERT INTO public.ambulances(id,hospital_id,organization_id,call_sign,type,status) VALUES(u,h,o,'Disposable unit ecaafa9c-c9d1-4cac-8318-5f8ceaf98181','basic','available'),(active_unit,h,o,'Disposable blocked unit ecaafa9c-c9d1-4cac-8318-5f8ceaf98181','basic','available');
 SELECT updated_at INTO expected FROM public.ambulances WHERE id=u;
 PERFORM set_config('request.jwt.claim.sub',other_actor::text,true);PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',other_actor,'role','authenticated')::text,true);
 caught:=false;BEGIN PERFORM public.retire_ambulance(u,expected);EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_CROSS_ORG';END IF;
 PERFORM set_config('request.jwt.claim.sub',patient::text,true);PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',patient,'role','authenticated')::text,true);
 caught:=false;BEGIN PERFORM public.retire_ambulance(u,expected);EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_PATIENT_RBAC';END IF;
 PERFORM set_config('request.jwt.claim.sub',a::text,true);PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',a,'role','authenticated')::text,true);
 caught:=false;BEGIN PERFORM public.retire_ambulance(u,'2000-01-01'::timestamptz);EXCEPTION WHEN serialization_failure THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_STALE';END IF;
 r:=public.staff_ambulance_responder(u,driver);staff:=(r->>'staffing_id')::uuid;
 IF NOT (r->>'success')::boolean THEN RAISE EXCEPTION 'AMBULANCE_LINKED_STAFF';END IF;
 UPDATE public.profiles SET assigned_ambulance_id=u::text WHERE id=driver;
 -- No settlement, real payment, API call or actual patient. Only synthetic
 -- history/active-reference rows inside forced rollback; scope is our IDs.
 INSERT INTO public.emergency_requests(id,user_id,hospital_id,ambulance_id,service_type,status,payment_status)
 VALUES(hist,patient,h,u,'ambulance','completed','pending'),
       (active_req,patient,h,active_unit,'ambulance','pending_approval','pending');
 INSERT INTO public.emergency_responder_assignments(id,emergency_request_id,ambulance_id,responder_id,organization_id,status)
 VALUES(assignment,hist,u,driver,o,'completed');
 SELECT updated_at INTO expected FROM public.ambulances WHERE id=active_unit;
 caught:=false;BEGIN PERFORM public.retire_ambulance(active_unit,expected);EXCEPTION WHEN check_violation THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_ACTIVE_BLOCK';END IF;
 SELECT updated_at INTO expected FROM public.ambulances WHERE id=u;
 r:=public.retire_ambulance(u,expected);
 IF NOT (r->>'success')::boolean OR r->>'status'<>'offline' OR (r->>'released_staffing_count')::int<>1 THEN RAISE EXCEPTION 'AMBULANCE_LINKED_RETIRE';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ambulances WHERE id=u AND retired_at IS NOT NULL AND status='offline' AND profile_id IS NULL AND current_call IS NULL AND telemetry_lease_expires_at IS NULL AND organization_id=o AND hospital_id=h)
 OR NOT EXISTS(SELECT 1 FROM public.emergency_requests WHERE id=hist AND ambulance_id=u AND status='completed')
 OR NOT EXISTS(SELECT 1 FROM public.emergency_responder_assignments WHERE id=assignment AND ambulance_id=u AND status='completed')
 OR NOT EXISTS(SELECT 1 FROM public.ambulance_staff_assignments WHERE id=staff AND status='ended' AND end_reason='ambulance_retired' AND ended_by=a)
 OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=driver AND assigned_ambulance_id IS NULL)
 OR NOT EXISTS(SELECT 1 FROM public.admin_audit_log WHERE action='ambulance_retired' AND admin_id=a AND details->>'ambulance_id'=u::text)
 OR NOT EXISTS(SELECT 1 FROM public.notifications WHERE user_id=driver AND event_key='ambulance_retirement:'||u::text||':'||driver::text)
 THEN RAISE EXCEPTION 'AMBULANCE_LINKED_RETENTION';END IF;
 r:=public.retire_ambulance(u,expected);IF r->>'already_retired'<>'true' THEN RAISE EXCEPTION 'AMBULANCE_LINKED_REPLAY';END IF;
 r:=public.ambulance_dispatch_readiness_snapshot(u,NULL);IF r->>'ready'<>'false' OR NOT (r->'reasons' ? 'ambulance_retired') THEN RAISE EXCEPTION 'AMBULANCE_LINKED_READINESS';END IF;
 IF EXISTS(SELECT 1 FROM public.nearby_ambulances(0,0,50) WHERE id=u) THEN RAISE EXCEPTION 'AMBULANCE_LINKED_DISCOVERY';END IF;
 caught:=false;BEGIN PERFORM public.staff_ambulance_responder(u,driver);EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_RESTAFF';END IF;
 caught:=false;BEGIN UPDATE public.ambulances SET status='available' WHERE id=u;EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_REACTIVATE';END IF;
 caught:=false;BEGIN UPDATE public.emergency_requests SET ambulance_id=NULL WHERE id=hist;EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_HISTORY_DETACH';END IF;
 caught:=false;BEGIN DELETE FROM public.ambulances WHERE id=u;EXCEPTION WHEN insufficient_privilege THEN caught:=true;END;
 IF NOT caught THEN RAISE EXCEPTION 'AMBULANCE_LINKED_DELETE';END IF;
 IF (SELECT count(*) FROM public.admin_audit_log WHERE action='ambulance_retired' AND details->>'ambulance_id'=u::text)<>1 OR
    (SELECT count(*) FROM public.notifications WHERE user_id=driver AND event_key='ambulance_retirement:'||u::text||':'||driver::text)<>1
 THEN RAISE EXCEPTION 'AMBULANCE_LINKED_DUPLICATE';END IF;
END $fixture$;$payload$;
  RAISE SQLSTATE 'ZA001' USING MESSAGE='AMBULANCE_ROLLBACK_SUCCESS';
 EXCEPTION WHEN SQLSTATE 'ZA001' THEN
  IF SQLERRM<>'AMBULANCE_ROLLBACK_SUCCESS' THEN RAISE;END IF;
 END;
 IF current_user IS DISTINCT FROM 'postgres'
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.ambulances'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.admin_audit_log'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)=current_user)
 OR to_regprocedure('public.retire_ambulance(uuid,timestamptz)') IS NOT NULL
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='ambulances' AND column_name='retired_at')
 OR NOT has_table_privilege('authenticated','public.ambulances','DELETE')
 OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>11
 OR md5(pg_get_functiondef('public.nearby_ambulances(double precision,double precision,integer)'::regprocedure)) IS DISTINCT FROM 'ab42eab9d546431dfb61f33299f4cb92'
 OR md5(pg_get_functiondef('public.ambulance_dispatch_readiness_snapshot(uuid,uuid)'::regprocedure)) IS DISTINCT FROM '5c938761ed79a13002661acd6a432ca8'
 OR md5(pg_get_functiondef('public.staff_ambulance_responder(uuid,uuid)'::regprocedure)) IS DISTINCT FROM 'd68306d08ecbb4ba5b752c9c39862323'
 OR md5(pg_get_functiondef('public.offer_responder_assignment(uuid,uuid,uuid,text)'::regprocedure)) IS DISTINCT FROM '076536b6950554058ed1d61eade586d0' THEN RAISE EXCEPTION 'AMBULANCE_LINKED_ROLLBACK_SCHEMA_RESIDUE';END IF;
 RAISE EXCEPTION 'IVISIT_AMBULANCE_RETIREMENT_LINKED_ROLLBACK_PASS';
END $outer$;
