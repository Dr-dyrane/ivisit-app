SET LOCAL lock_timeout = '5s';

SET LOCAL statement_timeout = '60s';

ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS staff_departed_at TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION public.p_is_departed_staff()
RETURNS BOOLEAN LANGUAGE SQL STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND staff_departed_at IS NOT NULL);
$$;

REVOKE ALL ON FUNCTION public.p_is_departed_staff() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.p_is_departed_staff() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.p_is_emergency_chat_participant(p_room_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_channel_type TEXT;
    v_request_user_id UUID;
    v_responder_id UUID;
    v_request_org_id UUID;
BEGIN
    IF p_room_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT room.channel_type
    INTO v_channel_type
    FROM public.emergency_chat_rooms room
    WHERE room.id = p_room_id;

    IF NOT FOUND OR v_channel_type <> 'emergency' THEN
        RETURN FALSE;
    END IF;

    IF public.p_is_admin() THEN
        RETURN TRUE;
    END IF;

    IF v_actor_id IS NULL THEN
        RETURN FALSE;
    END IF;

    IF public.p_is_departed_staff() THEN
        RETURN EXISTS (
            SELECT 1 FROM public.emergency_chat_rooms room
            JOIN public.emergency_requests request ON request.id = room.emergency_request_id
            WHERE room.id = p_room_id AND request.user_id = v_actor_id
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.emergency_chat_participants ecp
        WHERE ecp.room_id = p_room_id
          AND ecp.user_id = v_actor_id
          AND ecp.left_at IS NULL
    ) THEN
        RETURN TRUE;
    END IF;

    SELECT er.user_id, er.responder_id, h.organization_id
    INTO v_request_user_id, v_responder_id, v_request_org_id
    FROM public.emergency_chat_rooms ecr
    JOIN public.emergency_requests er ON er.id = ecr.emergency_request_id
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE ecr.id = p_room_id;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF v_request_user_id = v_actor_id OR v_responder_id = v_actor_id THEN
        RETURN TRUE;
    END IF;

    SELECT role, organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = v_actor_id;

    IF v_actor_role IN ('org_admin', 'dispatcher', 'provider')
       AND v_actor_org_id IS NOT NULL
       AND v_request_org_id IS NOT NULL
       AND v_actor_org_id = v_request_org_id THEN
        RETURN TRUE;
    END IF;

    RETURN FALSE;
END;
$$;

CREATE OR REPLACE FUNCTION public.p_is_async_consult_participant(p_room_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_visit_id UUID;
    v_patient_id UUID;
    v_doctor_profile_id UUID;
BEGIN
    IF p_room_id IS NULL OR v_actor_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT room.visit_id
    INTO v_visit_id
    FROM public.emergency_chat_rooms room
    WHERE room.id = p_room_id
      AND room.channel_type = 'telemedicine_async';

    IF NOT FOUND OR v_visit_id IS NULL THEN
        RETURN FALSE;
    END IF;

    IF public.p_is_departed_staff() THEN
        RETURN EXISTS (
            SELECT 1 FROM public.visits visit
            WHERE visit.id = v_visit_id AND visit.user_id = v_actor_id
              AND visit.care_mode = 'telemedicine_async'
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.emergency_chat_participants participant
        WHERE participant.room_id = p_room_id
          AND participant.user_id = v_actor_id
          AND participant.left_at IS NULL
    ) THEN
        RETURN TRUE;
    END IF;

    SELECT visit.user_id, doctor.profile_id
    INTO v_patient_id, v_doctor_profile_id
    FROM public.visits visit
    LEFT JOIN public.doctors doctor ON doctor.id = visit.doctor_id
    WHERE visit.id = v_visit_id
      AND visit.care_mode = 'telemedicine_async';

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    RETURN v_actor_id = v_patient_id OR v_actor_id = v_doctor_profile_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.p_can_read_visit(p_visit_id UUID)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.visits visit
        JOIN public.profiles actor ON actor.id = auth.uid()
        LEFT JOIN public.hospitals hospital ON hospital.id = visit.hospital_id
        LEFT JOIN public.emergency_requests request ON request.id = visit.request_id
        LEFT JOIN public.doctors visit_doctor ON visit_doctor.id = visit.doctor_id
        LEFT JOIN public.doctors request_doctor ON request_doctor.id = request.assigned_doctor_id
        LEFT JOIN public.emergency_responder_assignments assignment
          ON assignment.id = request.current_responder_assignment_id
        WHERE visit.id = p_visit_id
          AND (
              visit.user_id = auth.uid()
              OR actor.role = 'admin'
              OR (
                  actor.role = 'org_admin'
                  AND actor.organization_id IS NOT NULL
                  AND (
                      hospital.organization_id = actor.organization_id
                      OR request.dispatch_organization_id = actor.organization_id
                  )
              )
              OR (visit_doctor.profile_id = auth.uid() AND NOT public.p_is_departed_staff())
              OR (request_doctor.profile_id = auth.uid() AND NOT public.p_is_departed_staff())
              OR (request.responder_id = auth.uid() AND NOT public.p_is_departed_staff())
              OR (assignment.responder_id = auth.uid() AND NOT public.p_is_departed_staff())
          )
    );
$$;

DROP POLICY IF EXISTS "Assigned responders see their emergency requests" ON public.emergency_requests;
CREATE POLICY "Assigned responders see their emergency requests"
ON public.emergency_requests FOR SELECT
TO authenticated
USING (
    EXISTS (
        SELECT 1
        FROM public.emergency_responder_assignments assignment
        WHERE assignment.id = emergency_requests.current_responder_assignment_id
          AND assignment.emergency_request_id = emergency_requests.id
          AND assignment.responder_id = auth.uid() AND NOT public.p_is_departed_staff()
          AND assignment.status IN ('offered', 'accepted', 'arrived')
    )
);

DROP POLICY IF EXISTS "Emergency responder assignments are readable in role scope"
    ON public.emergency_responder_assignments;
CREATE POLICY "Emergency responder assignments are readable in role scope"
ON public.emergency_responder_assignments FOR SELECT
TO authenticated
USING (
    public.p_is_admin()
    OR (responder_id = auth.uid() AND NOT public.p_is_departed_staff())
    OR EXISTS (
        SELECT 1
        FROM public.profiles actor
        WHERE actor.id = auth.uid()
          AND actor.role IN ('org_admin', 'dispatcher')
          AND actor.organization_id IS NOT NULL
          AND actor.organization_id = emergency_responder_assignments.organization_id
    )
);

DROP POLICY IF EXISTS "Ambulance staffing is readable in role scope"
    ON public.ambulance_staff_assignments;
CREATE POLICY "Ambulance staffing is readable in role scope"
ON public.ambulance_staff_assignments FOR SELECT
TO authenticated
USING (
    public.p_is_admin()
    OR (responder_id = auth.uid() AND NOT public.p_is_departed_staff())
    OR EXISTS (
        SELECT 1
        FROM public.profiles actor
        WHERE actor.id = auth.uid()
          AND actor.role IN ('org_admin', 'dispatcher')
          AND actor.organization_id = ambulance_staff_assignments.organization_id
    )
);

DROP POLICY IF EXISTS "Onboarding evidence is readable in scope" ON public.organization_verification_documents;
CREATE POLICY "Onboarding evidence is readable in scope"
ON public.organization_verification_documents FOR SELECT
TO authenticated
USING (
    (uploaded_by = auth.uid() AND NOT public.p_is_departed_staff())
    OR organization_id = public.p_get_current_org_id()
    OR public.p_is_admin()
);

DROP POLICY IF EXISTS "Facility claims are readable in scope" ON public.organization_facility_claims;
CREATE POLICY "Facility claims are readable in scope"
ON public.organization_facility_claims FOR SELECT
TO authenticated
USING (
    (submitted_by = auth.uid() AND NOT public.p_is_departed_staff())
    OR organization_id = public.p_get_current_org_id()
    OR public.p_is_admin()
);

DROP POLICY IF EXISTS "Users see emergency status transitions in scope" ON public.emergency_status_transitions;
CREATE POLICY "Users see emergency status transitions in scope"
ON public.emergency_status_transitions FOR SELECT
TO authenticated
USING (
    EXISTS (
        SELECT 1
        FROM public.emergency_requests er
        LEFT JOIN public.hospitals h ON h.id = er.hospital_id
        WHERE er.id = emergency_status_transitions.emergency_request_id
          AND (
              er.user_id = auth.uid()
              OR (er.responder_id = auth.uid() AND NOT public.p_is_departed_staff())
              OR h.organization_id = public.p_get_current_org_id()
              OR public.p_is_admin()
          )
    )
);

DROP POLICY IF EXISTS "Ambulances are visible in role scope" ON public.ambulances;
CREATE POLICY "Ambulances are visible in role scope"
ON public.ambulances FOR SELECT
TO authenticated
USING (
    public.p_is_admin()
    OR EXISTS (
        SELECT 1
        FROM public.ambulance_staff_assignments staffing
        WHERE staffing.ambulance_id = ambulances.id
          AND staffing.responder_id = auth.uid() AND NOT public.p_is_departed_staff()
          AND staffing.status = 'active'
          AND staffing.starts_at <= NOW()
          AND (staffing.ends_at IS NULL OR staffing.ends_at > NOW())
    )
    OR EXISTS (
        SELECT 1
        FROM public.profiles actor
        LEFT JOIN public.hospitals hospital ON hospital.organization_id = actor.organization_id
        WHERE actor.id = auth.uid()
          AND actor.role IN ('org_admin', 'dispatcher')
          AND actor.organization_id IS NOT NULL
          AND (
              ambulances.organization_id = actor.organization_id
              OR (
                  ambulances.organization_id IS NULL
                  AND hospital.id = ambulances.hospital_id
              )
          )
    )
);

DROP POLICY IF EXISTS "Clinicians read own doctor schedules" ON public.doctor_schedules;
CREATE POLICY "Clinicians read own doctor schedules"
ON public.doctor_schedules FOR SELECT
TO authenticated
USING (
    EXISTS (
        SELECT 1
        FROM public.doctors doctor
        WHERE doctor.id = doctor_schedules.doctor_id
          AND doctor.profile_id = auth.uid() AND NOT public.p_is_departed_staff()
    )
);

CREATE OR REPLACE FUNCTION public.can_remove_unsubmitted_onboarding_evidence(p_path text)
RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF auth.uid() IS NULL OR (storage.foldername(p_path))[1] IS DISTINCT FROM 'onboarding'
       OR (storage.foldername(p_path))[2] IS DISTINCT FROM auth.uid()::text
       OR current_setting('transaction_isolation') <> 'read committed' THEN
        RETURN false;
    END IF;
    PERFORM 1 FROM storage.objects
      WHERE bucket_id = 'documents' AND name = p_path FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    RETURN NOT EXISTS (
        SELECT 1 FROM public.organization_verification_documents
        WHERE storage_path = p_path
    );
END;
$$;

REVOKE ALL ON FUNCTION public.can_remove_unsubmitted_onboarding_evidence(text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.can_remove_unsubmitted_onboarding_evidence(text) TO authenticated;

DROP POLICY IF EXISTS "Users remove unsubmitted onboarding evidence" ON storage.objects;
CREATE POLICY "Users remove unsubmitted onboarding evidence"
ON storage.objects FOR DELETE
TO authenticated
USING (
    bucket_id = 'documents'
    AND (storage.foldername(name))[1] = 'onboarding'
    AND (storage.foldername(name))[2] = auth.uid()::TEXT
    AND NOT EXISTS (
        SELECT 1
        FROM public.organization_verification_documents evidence
        WHERE evidence.storage_path = storage.objects.name
    )
    AND public.can_remove_unsubmitted_onboarding_evidence(name)
);

CREATE OR REPLACE FUNCTION public.get_ambulance_dispatch_readiness(
    p_ambulance_id UUID,
    p_request_id UUID DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_ambulance_org_id UUID;
    v_request_org_id UUID;
    v_request_dispatch_org_id UUID;
    v_snapshot JSONB;
BEGIN
    SELECT role, organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = v_actor_id;

    SELECT COALESCE(a.organization_id, hospital.organization_id)
    INTO v_ambulance_org_id
    FROM public.ambulances a
    LEFT JOIN public.hospitals hospital ON hospital.id = a.hospital_id
    WHERE a.id = p_ambulance_id;

    IF p_request_id IS NOT NULL THEN
        SELECT hospital.organization_id, request.dispatch_organization_id
        INTO v_request_org_id, v_request_dispatch_org_id
        FROM public.emergency_requests request
        LEFT JOIN public.hospitals hospital ON hospital.id = request.hospital_id
        WHERE request.id = p_request_id;
    END IF;

    IF v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF v_actor_role IN ('org_admin', 'dispatcher')
       AND (
            v_actor_org_id IS NULL
            OR v_ambulance_org_id IS DISTINCT FROM v_actor_org_id
            OR (
                p_request_id IS NOT NULL
                AND v_actor_org_id IS DISTINCT FROM v_request_org_id
                AND v_actor_org_id IS DISTINCT FROM v_request_dispatch_org_id
            )
       ) THEN
        RAISE EXCEPTION 'Unauthorized: dispatch readiness outside actor organization';
    END IF;

    v_snapshot := public.ambulance_dispatch_readiness_snapshot(p_ambulance_id, p_request_id);
    RETURN v_snapshot;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.get_eligible_ambulance_responders(
    p_organization_id UUID DEFAULT NULL
)
RETURNS TABLE (
    responder_id UUID,
    display_id TEXT,
    full_name TEXT,
    phone TEXT,
    provider_type TEXT,
    linked_ambulance_id UUID,
    active_request_id UUID,
    is_available BOOLEAN
) AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_target_org_id UUID;
BEGIN
    SELECT role, organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = v_actor_id;

    IF v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    v_target_org_id := COALESCE(p_organization_id, v_actor_org_id);
    IF v_target_org_id IS NULL THEN
        RAISE EXCEPTION 'organization id is required';
    END IF;

    IF v_actor_role IN ('org_admin', 'dispatcher') AND v_target_org_id IS DISTINCT FROM v_actor_org_id THEN
        RAISE EXCEPTION 'Unauthorized: responder roster outside actor organization';
    END IF;

    RETURN QUERY
    SELECT
        profile.id,
        profile.display_id,
        profile.full_name,
        profile.phone,
        profile.provider_type,
        staffing.ambulance_id,
        ambulance.current_call,
        staffing.id IS NULL
            OR (
                ambulance.current_call IS NULL
                AND LOWER(COALESCE(ambulance.status, 'available')) NOT IN ('dispatched', 'on_trip', 'en_route', 'on_scene')
            )
    FROM public.profiles profile
    LEFT JOIN public.ambulance_staff_assignments staffing
      ON staffing.responder_id = profile.id
     AND staffing.status = 'active'
     AND staffing.starts_at <= NOW()
     AND (staffing.ends_at IS NULL OR staffing.ends_at > NOW())
    LEFT JOIN public.ambulances ambulance ON ambulance.id = staffing.ambulance_id
    WHERE profile.organization_id = v_target_org_id
      AND profile.role = 'provider'
      AND profile.provider_type = 'driver'
      AND profile.onboarding_status IN ('complete', 'skipped')
    ORDER BY COALESCE(profile.full_name, profile.display_id, profile.id::TEXT);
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
       AND (v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin')) THEN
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

CREATE OR REPLACE FUNCTION public.dispatcher_release_responder_assignment(
    p_request_id UUID,
    p_reason TEXT
)
RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request_dispatch_org_id UUID;
    v_request_hospital_org_id UUID;
BEGIN
    SELECT actor.role, actor.organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles actor
    WHERE actor.id = v_actor_id;

    IF v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    SELECT request.dispatch_organization_id, hospital.organization_id
    INTO v_request_dispatch_org_id, v_request_hospital_org_id
    FROM public.emergency_requests request
    LEFT JOIN public.hospitals hospital ON hospital.id = request.hospital_id
    WHERE request.id = p_request_id
    FOR UPDATE OF request;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Emergency request not found');
    END IF;

    IF v_actor_role <> 'admin' AND (
       v_actor_org_id IS NULL OR (
           v_actor_org_id IS DISTINCT FROM v_request_dispatch_org_id
           AND v_actor_org_id IS DISTINCT FROM v_request_hospital_org_id
       )
    ) THEN
        RAISE EXCEPTION 'Unauthorized: request outside actor organization';
    END IF;

    RETURN public.release_current_responder_assignment(
        p_request_id,
        'released',
        p_reason,
        v_actor_id,
        v_actor_role
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.console_create_emergency_request(p_payload JSONB)
RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_is_admin BOOLEAN := public.p_is_admin();
    v_user_id UUID;
    v_hospital_id UUID;
    v_service_type TEXT;
    v_status TEXT;
    v_total_cost NUMERIC;
    v_payment_status TEXT;
    v_patient_snapshot JSONB;
    v_patient_location geometry;
    v_transition_reason TEXT;
    v_request public.emergency_requests%ROWTYPE;
    v_visit public.visits%ROWTYPE;
BEGIN
    SELECT role, organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = v_actor_id;

    IF v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
        RAISE EXCEPTION 'Payload is required';
    END IF;

    v_user_id := NULLIF(p_payload->>'user_id', '')::UUID;
    v_hospital_id := NULLIF(p_payload->>'hospital_id', '')::UUID;
    v_service_type := LOWER(
        COALESCE(
            NULLIF(p_payload->>'service_type', ''),
            CASE
                WHEN NULLIF(p_payload->>'bed_number', '') IS NOT NULL THEN 'bed'
                ELSE 'ambulance'
            END
        )
    );
    -- Console creation establishes request intent only. Lifecycle and payment
    -- truth must be advanced by their canonical backend receivers.
    v_status := 'pending_approval';
    v_total_cost := COALESCE(NULLIF(p_payload->>'total_cost', '')::NUMERIC, 0);
    v_payment_status := 'pending';
    v_patient_snapshot := COALESCE(
        p_payload->'patient_snapshot',
        CASE
            WHEN NULLIF(p_payload->>'description', '') IS NOT NULL
                THEN jsonb_build_object('description', p_payload->>'description')
            ELSE '{}'::JSONB
        END
    );
    v_patient_location := public.jsonb_to_point_geometry(
        COALESCE(
            p_payload->'patient_location',
            jsonb_build_object(
                'lat', p_payload->>'latitude',
                'lng', p_payload->>'longitude'
            )
        )
    );

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'user_id is required';
    END IF;

    IF v_service_type NOT IN ('ambulance', 'bed', 'booking') THEN
        v_service_type := 'ambulance';
    END IF;

    IF v_status NOT IN ('pending_approval', 'payment_declined', 'in_progress', 'accepted', 'arrived', 'completed', 'cancelled') THEN
        v_status := 'pending_approval';
    END IF;

    IF v_payment_status NOT IN ('pending', 'paid', 'completed', 'failed', 'refunded', 'declined') THEN
        v_payment_status := 'pending';
    END IF;

    v_transition_reason := COALESCE(
        NULLIF(p_payload->>'transition_reason', ''),
        NULLIF(p_payload->>'reason', ''),
        'console_created_emergency'
    );

    PERFORM public.set_emergency_transition_context(
        p_source => 'console_create_emergency_request',
        p_reason => v_transition_reason,
        p_actor_id => v_actor_id,
        p_actor_role => v_actor_role,
        p_metadata =>
        jsonb_build_object(
            'service_type', v_service_type,
            'payment_status', v_payment_status
        ),
        p_allow_status_write => false
    );

    IF NOT v_is_admin THEN
        IF v_hospital_id IS NULL THEN
            RAISE EXCEPTION 'hospital_id is required for org scoped creation';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM public.hospitals h
            WHERE h.id = v_hospital_id
              AND h.organization_id = v_actor_org_id
        ) THEN
            RAISE EXCEPTION 'Unauthorized: hospital out of scope';
        END IF;
    END IF;

    INSERT INTO public.emergency_requests (
        user_id,
        hospital_id,
        status,
        service_type,
        hospital_name,
        specialty,
        ambulance_type,
        bed_number,
        patient_snapshot,
        patient_location,
        total_cost,
        payment_status,
        updated_at
    ) VALUES (
        v_user_id,
        v_hospital_id,
        v_status,
        v_service_type,
        NULLIF(p_payload->>'hospital_name', ''),
        NULLIF(p_payload->>'specialty', ''),
        NULLIF(p_payload->>'ambulance_type', ''),
        NULLIF(p_payload->>'bed_number', ''),
        v_patient_snapshot,
        v_patient_location,
        v_total_cost,
        v_payment_status,
        NOW()
    )
    RETURNING * INTO v_request;

    -- Match the patient create_emergency_v4 contract: request creation is not
    -- successful unless its linked visit evidence is created in the same transaction.
    INSERT INTO public.visits (
        user_id,
        hospital_id,
        request_id,
        status,
        date,
        time,
        type,
        lifecycle_state,
        lifecycle_updated_at
    ) VALUES (
        v_user_id,
        v_hospital_id,
        v_request.id,
        'pending',
        TO_CHAR(NOW(), 'YYYY-MM-DD'),
        TO_CHAR(NOW(), 'HH24:MI:SS'),
        'emergency',
        'initiated',
        NOW()
    )
    RETURNING * INTO v_visit;

    RETURN jsonb_build_object(
        'success', true,
        'request_id', v_request.id,
        'request', to_jsonb(v_request),
        'visit_id', v_visit.id,
        'visit', to_jsonb(v_visit)
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE FUNCTION public.console_accept_bed_emergency(
    p_request_id UUID,
    p_hospital_id UUID DEFAULT NULL,
    p_bed_number TEXT DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_is_admin BOOLEAN := public.p_is_admin();
    v_request public.emergency_requests%ROWTYPE;
    v_request_org_id UUID;
    v_target_hospital_id UUID;
    v_target_hospital_name TEXT;
    v_target_hospital_org_id UUID;
    v_payment_state JSONB;
    v_updated public.emergency_requests%ROWTYPE;
BEGIN
    IF p_request_id IS NULL THEN
        RAISE EXCEPTION 'request id is required';
    END IF;

    SELECT profile.role, profile.organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles profile
    WHERE profile.id = v_actor_id;

    IF NOT v_is_service_role
       AND (v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher')) THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    SELECT request.*
    INTO v_request
    FROM public.emergency_requests request
    WHERE request.id = p_request_id
    FOR UPDATE OF request;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Emergency request not found';
    END IF;

    SELECT hospital.organization_id
    INTO v_request_org_id
    FROM public.hospitals hospital
    WHERE hospital.id = v_request.hospital_id;

    IF NOT v_is_service_role AND NOT v_is_admin
       AND (v_actor_org_id IS NULL OR v_request_org_id IS DISTINCT FROM v_actor_org_id) THEN
        RAISE EXCEPTION 'Unauthorized: bed request outside actor organization';
    END IF;
    IF v_request.service_type <> 'bed' THEN
        RAISE EXCEPTION 'Only bed requests can use this command';
    END IF;
    IF v_request.status = 'accepted' THEN
        RETURN jsonb_build_object('success', true, 'already_accepted', true, 'request', to_jsonb(v_request));
    END IF;
    IF v_request.status <> 'in_progress' THEN
        RAISE EXCEPTION 'Bed request is not ready for acceptance';
    END IF;

    v_target_hospital_id := COALESCE(p_hospital_id, v_request.hospital_id);
    SELECT hospital.name, hospital.organization_id
    INTO v_target_hospital_name, v_target_hospital_org_id
    FROM public.hospitals hospital
    WHERE hospital.id = v_target_hospital_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Target hospital not found';
    END IF;
    IF NOT v_is_service_role AND NOT v_is_admin AND (
        v_actor_org_id IS NULL
        OR v_target_hospital_org_id IS DISTINCT FROM v_actor_org_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: bed request outside actor organization';
    END IF;

    v_payment_state := public.emergency_dispatch_payment_snapshot(p_request_id);
    IF COALESCE((v_payment_state->>'ready')::BOOLEAN, false) = false THEN
        RAISE EXCEPTION 'Cannot accept a bed request before backend payment confirmation';
    END IF;

    PERFORM public.set_emergency_transition_context(
        p_source => 'console_accept_bed_emergency',
        p_reason => 'bed_reservation_accepted',
        p_actor_id => v_actor_id,
        p_actor_role => CASE WHEN v_is_service_role THEN 'service_role' ELSE v_actor_role END,
        p_metadata => jsonb_build_object(
            'request_id', p_request_id,
            'hospital_id', v_target_hospital_id,
            'bed_number', NULLIF(BTRIM(p_bed_number), '')
        ),
        p_allow_status_write => true
    );

    UPDATE public.emergency_requests
    SET hospital_id = v_target_hospital_id,
        hospital_name = v_target_hospital_name,
        bed_number = COALESCE(NULLIF(BTRIM(p_bed_number), ''), bed_number),
        status = 'accepted',
        updated_at = NOW()
    WHERE id = p_request_id
    RETURNING * INTO v_updated;

    IF v_updated.user_id IS NOT NULL THEN
        PERFORM public.emit_canonical_notification(
            p_event_key => 'emergency_request:' || p_request_id::TEXT || ':bed_accepted',
            p_recipient_user_id => v_updated.user_id,
            p_type => 'emergency',
            p_title => 'Bed request accepted',
            p_message => v_target_hospital_name || ' accepted your bed request.',
            p_priority => 'urgent',
            p_action_type => 'view_emergency_request',
            p_target_id => p_request_id,
            p_action_data => jsonb_build_object('id', p_request_id, 'requestId', p_request_id),
            p_metadata => jsonb_build_object(
                'eventName', 'emergency_request.bed_accepted',
                'requestId', p_request_id,
                'hospitalId', v_target_hospital_id,
                'organizationId', v_target_hospital_org_id
            ),
            p_icon => 'bed-outline',
            p_color => 'success'
        );
    END IF;

    RETURN jsonb_build_object('success', true, 'request', to_jsonb(v_updated));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.console_dispatch_emergency(
    p_request_id UUID,
    p_ambulance_id UUID,
    p_hospital_id UUID DEFAULT NULL,
    p_hospital_name TEXT DEFAULT NULL,
    p_bed_number TEXT DEFAULT NULL,
    p_responder_name TEXT DEFAULT NULL,
    p_responder_phone TEXT DEFAULT NULL,
    p_responder_vehicle_type TEXT DEFAULT NULL,
    p_responder_vehicle_plate TEXT DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_is_admin BOOLEAN := public.p_is_admin();
    v_req_status TEXT;
    v_req_payment_status TEXT;
    v_req_hospital_id UUID;
    v_req_org_id UUID;
    v_req_current_ambulance_id UUID;
    v_amb_status TEXT;
    v_amb_hospital_id UUID;
    v_amb_org_id UUID;
    v_amb_profile_id UUID;
    v_amb_current_call UUID;
    v_driver_name TEXT;
    v_driver_phone TEXT;
    v_amb_type TEXT;
    v_amb_plate TEXT;
    v_effective_hospital_id UUID;
    v_effective_hospital_name TEXT;
    v_updated public.emergency_requests%ROWTYPE;
    v_payment_state JSONB;
    v_offer_result JSONB;
BEGIN
    IF p_request_id IS NULL OR p_ambulance_id IS NULL THEN
        RAISE EXCEPTION 'request id and ambulance id are required';
    END IF;

    SELECT role, organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = v_actor_id;

    IF v_actor_id IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    SELECT er.status, er.payment_status, er.hospital_id,
           COALESCE(er.dispatch_organization_id, h.organization_id), er.ambulance_id
    INTO v_req_status, v_req_payment_status, v_req_hospital_id, v_req_org_id, v_req_current_ambulance_id
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = p_request_id
    FOR UPDATE OF er;

    v_req_status := public.canonicalize_emergency_status(v_req_status, v_req_status);
    v_req_payment_status := LOWER(COALESCE(v_req_payment_status, 'pending'));
    IF v_req_status IS NULL THEN
        RAISE EXCEPTION 'Emergency request not found';
    END IF;

    IF v_req_status IN ('completed', 'cancelled', 'payment_declined') THEN
        RAISE EXCEPTION 'Cannot dispatch a terminal emergency request';
    END IF;

    IF v_req_status <> 'in_progress' THEN
        RAISE EXCEPTION 'Request is not awaiting a responder offer';
    END IF;

    v_payment_state := public.emergency_dispatch_payment_snapshot(p_request_id);
    IF COALESCE((v_payment_state->>'ready')::BOOLEAN, false) = false THEN
        RAISE EXCEPTION 'Cannot dispatch before backend payment confirmation';
    END IF;

    SELECT a.status, a.hospital_id, COALESCE(a.organization_id, h.organization_id),
           a.profile_id, a.current_call, a.type, a.vehicle_number, p.full_name, p.phone
    INTO v_amb_status, v_amb_hospital_id, v_amb_org_id, v_amb_profile_id, v_amb_current_call, v_amb_type, v_amb_plate, v_driver_name, v_driver_phone
    FROM public.ambulances a
    LEFT JOIN public.hospitals h ON h.id = a.hospital_id
    LEFT JOIN public.profiles p ON p.id = a.profile_id
    WHERE a.id = p_ambulance_id
    FOR UPDATE OF a;

    IF v_amb_status IS NULL THEN
        RAISE EXCEPTION 'Ambulance not found';
    END IF;

    IF v_amb_status NOT IN ('available', 'dispatched') THEN
        RAISE EXCEPTION 'Ambulance is not dispatchable';
    END IF;

    IF v_amb_status = 'dispatched' AND v_amb_current_call IS DISTINCT FROM p_request_id THEN
        RAISE EXCEPTION 'Ambulance is currently assigned to another request';
    END IF;

    IF NOT v_is_admin THEN
        IF v_actor_org_id IS NULL OR v_req_org_id IS DISTINCT FROM v_actor_org_id OR v_amb_org_id IS DISTINCT FROM v_actor_org_id THEN
            RAISE EXCEPTION 'Unauthorized: dispatch scope violation';
        END IF;
    END IF;

    v_effective_hospital_id := COALESCE(p_hospital_id, v_req_hospital_id, v_amb_hospital_id);
    v_effective_hospital_name := p_hospital_name;
    IF v_effective_hospital_name IS NULL AND v_effective_hospital_id IS NOT NULL THEN
        SELECT name INTO v_effective_hospital_name FROM public.hospitals WHERE id = v_effective_hospital_id;
    END IF;

    IF NOT v_is_admin AND v_effective_hospital_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
        FROM public.hospitals hospital
        WHERE hospital.id = v_effective_hospital_id
          AND hospital.organization_id = v_actor_org_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: target hospital outside actor organization';
    END IF;

    -- A rejected offer must not leave a different destination or bed on the request.
    -- Preserve the established structured failure receipt while rolling back the
    -- whole attempted mutation in this subtransaction.
    BEGIN
        UPDATE public.emergency_requests er
        SET hospital_id = COALESCE(v_effective_hospital_id, er.hospital_id),
            hospital_name = COALESCE(v_effective_hospital_name, er.hospital_name),
            bed_number = COALESCE(NULLIF(p_bed_number, ''), er.bed_number),
            updated_at = NOW()
        WHERE er.id = p_request_id;

        v_offer_result := public.offer_responder_assignment(
            p_request_id,
            p_ambulance_id,
            v_actor_id,
            'console_dispatch_emergency'
        );

        IF COALESCE((v_offer_result->>'success')::BOOLEAN, false) = false THEN
            RAISE EXCEPTION USING ERRCODE = 'IV001', MESSAGE = 'Responder offer was rejected';
        END IF;
    EXCEPTION WHEN SQLSTATE 'IV001' THEN
        RETURN v_offer_result;
    END;

    SELECT * INTO v_updated
    FROM public.emergency_requests
    WHERE id = p_request_id;

    RETURN v_offer_result || jsonb_build_object('request', to_jsonb(v_updated));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE FUNCTION public.discharge_patient(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_request_id UUID;
    v_request_org_id UUID;
    v_service_type TEXT;
    v_current_status TEXT;
BEGIN
    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for bed discharge';
        END IF;

    END IF;

    IF request_uuid IS NULL OR BTRIM(request_uuid) = '' THEN
        RETURN FALSE;
    END IF;

    IF request_uuid ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
        v_request_id := request_uuid::UUID;
    ELSE
        v_request_id := public.get_entity_id(request_uuid);
    END IF;

    IF v_request_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT h.organization_id, er.service_type, er.status
    INTO v_request_org_id, v_service_type, v_current_status
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = v_request_id
    FOR UPDATE OF er;

    IF NOT FOUND OR v_service_type IS DISTINCT FROM 'bed' THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_role IN ('org_admin', 'dispatcher')
           AND (v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id) THEN
            RAISE EXCEPTION 'Unauthorized: request outside actor organization';
        END IF;
    END IF;

    v_current_status := public.canonicalize_emergency_status(v_current_status, v_current_status);
    IF v_current_status = 'completed' THEN
        RETURN TRUE;
    END IF;

    IF NOT public.is_valid_emergency_status_transition(v_current_status, 'completed') THEN
        RAISE EXCEPTION 'Illegal emergency status transition: % -> completed', v_current_status;
    END IF;

    PERFORM public.set_emergency_transition_context(
        p_source => 'discharge_patient',
        p_reason => 'patient_discharged',
        p_actor_id => v_actor_id,
        p_actor_role => CASE
            WHEN v_is_service_role THEN 'service_role'
            ELSE COALESCE(v_actor_role, 'unknown')
        END,
        p_metadata => jsonb_build_object(
            'request_id', v_request_id,
            'service_type', v_service_type,
            'previous_status', v_current_status
        ),
        p_allow_status_write => true
    );

    UPDATE public.emergency_requests
    SET status = 'completed',
        updated_at = NOW()
    WHERE id = v_request_id
      AND service_type = 'bed';

    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.cancel_bed_reservation(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_request_id UUID;
    v_request_org_id UUID;
    v_service_type TEXT;
    v_current_status TEXT;
BEGIN
    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for bed cancel';
        END IF;

    END IF;

    IF request_uuid IS NULL OR BTRIM(request_uuid) = '' THEN
        RETURN FALSE;
    END IF;

    IF request_uuid ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
        v_request_id := request_uuid::UUID;
    ELSE
        v_request_id := public.get_entity_id(request_uuid);
    END IF;

    IF v_request_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT h.organization_id, er.service_type, er.status
    INTO v_request_org_id, v_service_type, v_current_status
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = v_request_id
    FOR UPDATE OF er;

    IF NOT FOUND OR v_service_type IS DISTINCT FROM 'bed' THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_role IN ('org_admin', 'dispatcher')
           AND (v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id) THEN
            RAISE EXCEPTION 'Unauthorized: request outside actor organization';
        END IF;
    END IF;

    v_current_status := public.canonicalize_emergency_status(v_current_status, v_current_status);
    IF v_current_status = 'cancelled' THEN
        RETURN TRUE;
    END IF;

    IF v_current_status = 'completed' THEN
        RAISE EXCEPTION 'Cannot cancel completed bed reservation';
    END IF;

    IF NOT public.is_valid_emergency_status_transition(v_current_status, 'cancelled') THEN
        RAISE EXCEPTION 'Illegal emergency status transition: % -> cancelled', v_current_status;
    END IF;

    PERFORM public.set_emergency_transition_context(
        p_source => 'cancel_bed_reservation',
        p_reason => 'bed_reservation_cancelled',
        p_actor_id => v_actor_id,
        p_actor_role => CASE
            WHEN v_is_service_role THEN 'service_role'
            ELSE COALESCE(v_actor_role, 'unknown')
        END,
        p_metadata => jsonb_build_object(
            'request_id', v_request_id,
            'service_type', v_service_type,
            'previous_status', v_current_status
        ),
        p_allow_status_write => true
    );

    UPDATE public.emergency_requests
    SET status = 'cancelled',
        updated_at = NOW()
    WHERE id = v_request_id
      AND service_type = 'bed';

    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION public.ensure_emergency_chat_room(p_request_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request RECORD;
    v_room public.emergency_chat_rooms%ROWTYPE;
BEGIN
    IF p_request_id IS NULL THEN
        RAISE EXCEPTION 'request_id is required';
    END IF;

    SELECT er.*, h.organization_id AS request_org_id, v.id AS visit_id
    INTO v_request
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    LEFT JOIN public.visits v ON v.request_id = er.id
    WHERE er.id = p_request_id
    ORDER BY v.created_at DESC
    LIMIT 1
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Emergency request not found';
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF NOT (
            v_actor_id = v_request.user_id
            OR (v_actor_id = v_request.responder_id AND NOT public.p_is_departed_staff())
            OR v_actor_role = 'admin'
            OR (
                v_actor_role IN ('org_admin', 'dispatcher', 'provider')
                AND v_actor_org_id IS NOT NULL
                AND v_request.request_org_id IS NOT NULL
                AND v_actor_org_id = v_request.request_org_id
            )
        ) THEN
            RAISE EXCEPTION 'Unauthorized: request outside actor scope';
        END IF;
    END IF;

    INSERT INTO public.emergency_chat_rooms (
        emergency_request_id,
        visit_id,
        created_by
    )
    VALUES (
        p_request_id,
        v_request.visit_id,
        v_actor_id
    )
    ON CONFLICT (emergency_request_id) DO UPDATE
    SET visit_id = COALESCE(EXCLUDED.visit_id, public.emergency_chat_rooms.visit_id)
    RETURNING * INTO v_room;

    UPDATE public.emergency_requests
    SET communication_room_id = v_room.id,
        updated_at = NOW()
    WHERE id = p_request_id
      AND communication_room_id IS DISTINCT FROM v_room.id;

    IF v_request.user_id IS NOT NULL THEN
        INSERT INTO public.emergency_chat_participants (
            room_id,
            user_id,
            role,
            display_name_snapshot
        )
        SELECT
            v_room.id,
            p.id,
            'patient',
            COALESCE(
                NULLIF(BTRIM(p.full_name), ''),
                NULLIF(BTRIM(CONCAT_WS(' ', NULLIF(p.first_name, ''), NULLIF(p.last_name, ''))), ''),
                NULLIF(BTRIM(p.email), ''),
                NULLIF(BTRIM(p.phone), '')
            )
        FROM public.profiles p
        WHERE p.id = v_request.user_id
        ON CONFLICT (room_id, user_id) DO UPDATE
        SET left_at = NULL,
            updated_at = NOW();
    END IF;

    IF v_request.responder_id IS NOT NULL
       AND v_request.responder_id IS DISTINCT FROM v_request.user_id THEN
        INSERT INTO public.emergency_chat_participants (
            room_id,
            user_id,
            role,
            display_name_snapshot
        )
        SELECT
            v_room.id,
            p.id,
            CASE WHEN v_request.service_type = 'ambulance' THEN 'driver' ELSE 'provider' END,
            COALESCE(
                NULLIF(BTRIM(p.full_name), ''),
                NULLIF(BTRIM(CONCAT_WS(' ', NULLIF(p.first_name, ''), NULLIF(p.last_name, ''))), ''),
                NULLIF(BTRIM(p.email), ''),
                NULLIF(BTRIM(p.phone), '')
            )
        FROM public.profiles p
        WHERE p.id = v_request.responder_id
        ON CONFLICT (room_id, user_id) DO UPDATE
        SET left_at = NULL,
            updated_at = NOW();
    END IF;

    RETURN jsonb_build_object(
        'room',
        to_jsonb(v_room),
        'participants',
        (
            SELECT COALESCE(jsonb_agg(to_jsonb(ecp) ORDER BY ecp.joined_at), '[]'::jsonb)
            FROM public.emergency_chat_participants ecp
            WHERE ecp.room_id = v_room.id
        )
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.ensure_async_consult_room(p_visit_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_visit RECORD;
    v_room public.emergency_chat_rooms%ROWTYPE;
    v_patient_name TEXT;
    v_doctor_name TEXT;
BEGIN
    IF p_visit_id IS NULL THEN
        RAISE EXCEPTION 'visit_id is required';
    END IF;

    SELECT
        visit.*,
        doctor.profile_id AS doctor_profile_id,
        doctor.name AS canonical_doctor_name
    INTO v_visit
    FROM public.visits visit
    JOIN public.doctors doctor ON doctor.id = visit.doctor_id
    WHERE visit.id = p_visit_id
    FOR UPDATE OF visit;

    IF NOT FOUND OR v_visit.care_mode <> 'telemedicine_async' OR v_visit.request_id IS NOT NULL THEN
        RAISE EXCEPTION 'Visit is not an asynchronous telemedicine visit';
    END IF;

    IF v_visit.status NOT IN ('upcoming', 'in_progress') THEN
        RAISE EXCEPTION 'Consult room is unavailable for a closed visit';
    END IF;

    IF v_visit.doctor_profile_id IS NULL THEN
        RAISE EXCEPTION 'Assigned clinician does not have an authenticated profile';
    END IF;

    IF NOT v_is_service_role
       AND v_actor_id IS DISTINCT FROM v_visit.user_id
       AND (v_actor_id IS DISTINCT FROM v_visit.doctor_profile_id OR public.p_is_departed_staff()) THEN
        RAISE EXCEPTION 'Unauthorized: visit outside actor scope';
    END IF;

    SELECT room.*
    INTO v_room
    FROM public.emergency_chat_rooms room
    WHERE room.channel_type = 'telemedicine_async'
      AND room.visit_id = p_visit_id
    LIMIT 1
    FOR UPDATE;

    IF v_room.id IS NULL THEN
        INSERT INTO public.emergency_chat_rooms (
            emergency_request_id,
            visit_id,
            channel_type,
            created_by,
            status
        )
        VALUES (
            NULL,
            p_visit_id,
            'telemedicine_async',
            COALESCE(v_actor_id, v_visit.user_id),
            'active'
        )
        RETURNING * INTO v_room;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(profile.full_name), ''),
        NULLIF(BTRIM(CONCAT_WS(' ', NULLIF(profile.first_name, ''), NULLIF(profile.last_name, ''))), ''),
        NULLIF(BTRIM(profile.email), ''),
        'Patient'
    )
    INTO v_patient_name
    FROM public.profiles profile
    WHERE profile.id = v_visit.user_id;

    SELECT COALESCE(
        NULLIF(BTRIM(profile.full_name), ''),
        NULLIF(BTRIM(CONCAT_WS(' ', NULLIF(profile.first_name, ''), NULLIF(profile.last_name, ''))), ''),
        NULLIF(BTRIM(v_visit.canonical_doctor_name), ''),
        'Clinician'
    )
    INTO v_doctor_name
    FROM public.profiles profile
    WHERE profile.id = v_visit.doctor_profile_id;

    INSERT INTO public.emergency_chat_participants (
        room_id,
        user_id,
        role,
        display_name_snapshot
    )
    VALUES (
        v_room.id,
        v_visit.user_id,
        'patient',
        COALESCE(v_patient_name, 'Patient')
    )
    ON CONFLICT (room_id, user_id) DO UPDATE
    SET role = 'patient',
        display_name_snapshot = EXCLUDED.display_name_snapshot,
        left_at = NULL,
        updated_at = NOW();

    INSERT INTO public.emergency_chat_participants (
        room_id,
        user_id,
        role,
        display_name_snapshot
    )
    VALUES (
        v_room.id,
        v_visit.doctor_profile_id,
        'provider',
        COALESCE(v_doctor_name, v_visit.canonical_doctor_name, 'Clinician')
    )
    ON CONFLICT (room_id, user_id) DO UPDATE
    SET role = 'provider',
        display_name_snapshot = EXCLUDED.display_name_snapshot,
        left_at = NULL,
        updated_at = NOW();

    RETURN to_jsonb(v_room);
END;
$$;

CREATE OR REPLACE FUNCTION public.transition_scheduled_visit(
    p_visit_id UUID,
    p_action TEXT,
    p_scheduled_start_at TIMESTAMPTZ DEFAULT NULL,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_action TEXT := LOWER(BTRIM(COALESCE(p_action, '')));
    v_visit RECORD;
    v_duration INTERVAL;
    v_new_end_at TIMESTAMPTZ;
    v_local_start TIMESTAMP;
    v_local_end TIMESTAMP;
    v_new_doctor public.doctors%ROWTYPE;
    v_selected_doctor_id UUID;
    v_room_id UUID;
    v_is_patient BOOLEAN := false;
    v_is_clinician BOOLEAN := false;
    v_is_org_admin BOOLEAN := false;
    v_is_admin BOOLEAN := false;
    v_transition_event_id UUID := gen_random_uuid();
    v_previous_doctor_profile_id UUID;
    v_current_doctor_profile_id UUID;
    v_notification_title TEXT;
    v_notification_message TEXT;
BEGIN
    IF p_visit_id IS NULL OR v_action NOT IN ('cancel', 'reschedule', 'start', 'complete', 'no_show') THEN
        RAISE EXCEPTION 'Valid visit_id and action are required';
    END IF;

    IF p_reason IS NOT NULL AND char_length(p_reason) > 500 THEN
        RAISE EXCEPTION 'Reason cannot exceed 500 characters';
    END IF;

    SELECT
        visit.*,
        hospital.organization_id AS visit_org_id,
        hospital.timezone AS hospital_timezone,
        hospital.timezone_confirmed_at AS hospital_timezone_confirmed_at,
        hospital.booking_eligible AS hospital_booking_eligible,
        hospital.status AS hospital_status,
        doctor.profile_id AS doctor_profile_id
    INTO v_visit
    FROM public.visits visit
    JOIN public.hospitals hospital ON hospital.id = visit.hospital_id
    JOIN public.doctors doctor ON doctor.id = visit.doctor_id
    WHERE visit.id = p_visit_id
    FOR UPDATE OF visit
    FOR SHARE OF hospital;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Scheduled visit not found';
    END IF;

    IF v_visit.care_mode IS NULL OR v_visit.request_id IS NOT NULL THEN
        RAISE EXCEPTION 'Emergency and legacy visits use their existing lifecycle receivers';
    END IF;

    v_previous_doctor_profile_id := v_visit.doctor_profile_id;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT profile.role, profile.organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles profile
        WHERE profile.id = v_actor_id;
    END IF;

    v_is_patient := v_actor_id IS NOT NULL
        AND v_actor_id IS NOT DISTINCT FROM v_visit.user_id;
    v_is_clinician := v_actor_id IS NOT NULL
        AND v_visit.doctor_profile_id IS NOT NULL
        AND v_actor_id = v_visit.doctor_profile_id
        AND NOT public.p_is_departed_staff();
    v_is_admin := v_is_service_role OR COALESCE(v_actor_role = 'admin', false);
    v_is_org_admin := COALESCE(
        v_actor_role = 'org_admin'
        AND v_actor_org_id IS NOT NULL
        AND v_actor_org_id = v_visit.visit_org_id,
        false
    );

    IF v_action = 'cancel' THEN
        IF v_visit.status <> 'upcoming' THEN
            RAISE EXCEPTION 'Only an upcoming visit can be cancelled';
        END IF;

        IF NOT (v_is_admin OR v_is_org_admin OR v_is_patient) THEN
            RAISE EXCEPTION 'Unauthorized: cancellation outside actor scope';
        END IF;

        IF v_is_patient AND NOT (v_is_admin OR v_is_org_admin)
           AND v_visit.scheduled_start_at <= NOW() + INTERVAL '2 hours' THEN
            RAISE EXCEPTION 'Patient cancellation closes 2 hours before the visit';
        END IF;

        UPDATE public.visits
        SET status = 'cancelled',
            lifecycle_state = 'cancelled',
            lifecycle_updated_at = NOW(),
            updated_at = NOW()
        WHERE id = p_visit_id;

        UPDATE public.emergency_chat_rooms
        SET status = 'archived',
            archived_at = COALESCE(archived_at, NOW()),
            updated_at = NOW()
        WHERE channel_type = 'telemedicine_async'
          AND visit_id = p_visit_id
          AND status <> 'archived';

    ELSIF v_action = 'reschedule' THEN
        IF v_visit.status <> 'upcoming' OR p_scheduled_start_at IS NULL THEN
            RAISE EXCEPTION 'An upcoming visit and new start time are required';
        END IF;

        IF NOT (v_is_admin OR v_is_org_admin OR v_is_patient) THEN
            RAISE EXCEPTION 'Unauthorized: reschedule outside actor scope';
        END IF;

        IF v_is_patient AND NOT (v_is_admin OR v_is_org_admin)
           AND v_visit.scheduled_start_at <= NOW() + INTERVAL '2 hours' THEN
            RAISE EXCEPTION 'Patient rescheduling closes 2 hours before the visit';
        END IF;

        IF NULLIF(BTRIM(COALESCE(v_visit.specialty, '')), '') IS NULL THEN
            RAISE EXCEPTION 'Scheduled visit specialty is unavailable';
        END IF;

        IF v_visit.hospital_timezone_confirmed_at IS NULL THEN
            RAISE EXCEPTION 'Facility timezone is not confirmed';
        END IF;

        IF v_visit.hospital_booking_eligible IS DISTINCT FROM true
           OR v_visit.hospital_status <> 'available' THEN
            RAISE EXCEPTION 'Facility is not available for rescheduling';
        END IF;

        v_duration := public.p_scheduled_visit_duration(v_visit.care_mode);
        v_new_end_at := p_scheduled_start_at + v_duration;
        v_local_start := p_scheduled_start_at AT TIME ZONE v_visit.hospital_timezone;
        v_local_end := v_new_end_at AT TIME ZONE v_visit.hospital_timezone;

        IF p_scheduled_start_at < NOW() + INTERVAL '5 minutes'
           OR p_scheduled_start_at > NOW() + INTERVAL '90 days'
           OR v_local_start::DATE <> v_local_end::DATE
           OR MOD(EXTRACT(MINUTE FROM v_local_start)::INTEGER, 15) <> 0
           OR EXTRACT(SECOND FROM v_local_start) <> 0 THEN
            RAISE EXCEPTION 'New start must be a same-day 15-minute slot within 90 days';
        END IF;

        PERFORM pg_advisory_xact_lock(
            hashtextextended('scheduled-patient:' || v_visit.user_id::TEXT, 0)
        );

        IF EXISTS (
            SELECT 1
            FROM public.visits patient_visit
            WHERE patient_visit.user_id = v_visit.user_id
              AND patient_visit.care_mode IS NOT NULL
              AND patient_visit.status IN ('upcoming', 'in_progress')
              AND patient_visit.id IS DISTINCT FROM p_visit_id
              AND patient_visit.scheduled_start_at < v_new_end_at
              AND patient_visit.scheduled_end_at > p_scheduled_start_at
        ) THEN
            RAISE EXCEPTION 'Patient already has a scheduled visit in this time window';
        END IF;

        PERFORM pg_advisory_xact_lock(
            hashtextextended(
                'book:' || v_visit.hospital_id::TEXT || ':' || LOWER(v_visit.specialty) || ':' || p_scheduled_start_at::TEXT,
                0
            )
        );

        v_selected_doctor_id := public.p_select_bookable_doctor(
            v_visit.hospital_id,
            v_visit.specialty,
            v_visit.care_mode,
            p_scheduled_start_at,
            v_new_end_at,
            p_visit_id
        );

        IF v_selected_doctor_id IS NULL THEN
            RAISE EXCEPTION 'No clinician is available for the new slot';
        END IF;

        SELECT doctor.*
        INTO STRICT v_new_doctor
        FROM public.doctors doctor
        WHERE doctor.id = v_selected_doctor_id;

        SELECT room.id
        INTO v_room_id
        FROM public.emergency_chat_rooms room
        WHERE room.channel_type = 'telemedicine_async'
          AND room.visit_id = p_visit_id
        FOR UPDATE;

        UPDATE public.visits
        SET doctor_id = v_new_doctor.id,
            doctor_name = v_new_doctor.name,
            doctor = v_new_doctor.name,
            doctor_image = v_new_doctor.image,
            scheduled_start_at = p_scheduled_start_at,
            scheduled_end_at = v_new_end_at,
            scheduled_timezone = v_visit.hospital_timezone,
            date = TO_CHAR(v_local_start, 'YYYY-MM-DD'),
            time = TO_CHAR(v_local_start, 'HH12:MI AM'),
            lifecycle_state = 'rescheduled',
            lifecycle_updated_at = NOW(),
            updated_at = NOW()
        WHERE id = p_visit_id;

        IF v_room_id IS NOT NULL
           AND v_visit.doctor_profile_id IS DISTINCT FROM v_new_doctor.profile_id THEN
            UPDATE public.emergency_chat_participants
            SET left_at = COALESCE(left_at, NOW()),
                updated_at = NOW()
            WHERE room_id = v_room_id
              AND user_id = v_visit.doctor_profile_id
              AND left_at IS NULL;

            INSERT INTO public.emergency_chat_participants (
                room_id,
                user_id,
                role,
                display_name_snapshot
            )
            VALUES (
                v_room_id,
                v_new_doctor.profile_id,
                'provider',
                v_new_doctor.name
            )
            ON CONFLICT (room_id, user_id) DO UPDATE
            SET role = 'provider',
                display_name_snapshot = EXCLUDED.display_name_snapshot,
                left_at = NULL,
                updated_at = NOW();
        END IF;

    ELSIF v_action = 'start' THEN
        IF v_visit.status <> 'upcoming' THEN
            RAISE EXCEPTION 'Only an upcoming visit can be started';
        END IF;

        IF NOT (v_is_admin OR v_is_org_admin OR v_is_clinician) THEN
            RAISE EXCEPTION 'Unauthorized: assigned clinician or schedule administrator required';
        END IF;

        IF NOW() < v_visit.scheduled_start_at - INTERVAL '30 minutes'
           OR NOW() > v_visit.scheduled_end_at + INTERVAL '30 minutes' THEN
            RAISE EXCEPTION 'Visit can start only within its clinical window';
        END IF;

        UPDATE public.visits
        SET status = 'in_progress',
            lifecycle_state = 'in_progress',
            lifecycle_updated_at = NOW(),
            updated_at = NOW()
        WHERE id = p_visit_id;

    ELSIF v_action = 'complete' THEN
        IF v_visit.status <> 'in_progress' THEN
            RAISE EXCEPTION 'Only an in-progress visit can be completed';
        END IF;

        IF NOT (v_is_admin OR v_is_org_admin OR v_is_clinician) THEN
            RAISE EXCEPTION 'Unauthorized: assigned clinician or schedule administrator required';
        END IF;

        UPDATE public.visits
        SET status = 'completed',
            lifecycle_state = 'completed',
            lifecycle_updated_at = NOW(),
            updated_at = NOW()
        WHERE id = p_visit_id;

        UPDATE public.emergency_chat_rooms
        SET status = 'archived',
            archived_at = COALESCE(archived_at, NOW()),
            updated_at = NOW()
        WHERE channel_type = 'telemedicine_async'
          AND visit_id = p_visit_id
          AND status <> 'archived';

    ELSE
        IF v_visit.status <> 'upcoming' OR NOW() < v_visit.scheduled_start_at + INTERVAL '15 minutes' THEN
            RAISE EXCEPTION 'No-show is available 15 minutes after an upcoming visit starts';
        END IF;

        IF NOT (v_is_admin OR v_is_org_admin OR v_is_clinician) THEN
            RAISE EXCEPTION 'Unauthorized: assigned clinician or schedule administrator required';
        END IF;

        UPDATE public.visits
        SET status = 'cancelled',
            lifecycle_state = 'no_show',
            lifecycle_updated_at = NOW(),
            updated_at = NOW()
        WHERE id = p_visit_id;

        UPDATE public.emergency_chat_rooms
        SET status = 'archived',
            archived_at = COALESCE(archived_at, NOW()),
            updated_at = NOW()
        WHERE channel_type = 'telemedicine_async'
          AND visit_id = p_visit_id
          AND status <> 'archived';
    END IF;

    INSERT INTO public.user_activity (
        user_id,
        action,
        entity_type,
        entity_id,
        description,
        metadata
    )
    VALUES (
        v_actor_id,
        'scheduled_visit.' || v_action,
        'visit',
        p_visit_id,
        NULLIF(BTRIM(COALESCE(p_reason, '')), ''),
        jsonb_build_object(
            'service_role', v_is_service_role,
            'previous_status', v_visit.status,
            'new_start_at', p_scheduled_start_at,
            'transition_event_id', v_transition_event_id
        )
    );

    SELECT visit.*
    INTO v_visit
    FROM public.visits visit
    WHERE visit.id = p_visit_id;

    SELECT doctor.profile_id
    INTO v_current_doctor_profile_id
    FROM public.doctors doctor
    WHERE doctor.id = v_visit.doctor_id;

    v_notification_title := CASE v_action
        WHEN 'cancel' THEN 'Visit cancelled'
        WHEN 'reschedule' THEN 'Visit rescheduled'
        WHEN 'start' THEN 'Visit started'
        WHEN 'complete' THEN 'Visit completed'
        ELSE 'Visit marked as missed'
    END;
    v_notification_message := CASE v_action
        WHEN 'cancel' THEN 'This scheduled visit was cancelled.'
        WHEN 'reschedule' THEN 'This visit has a new appointment time.'
        WHEN 'start' THEN 'The clinician started this scheduled visit.'
        WHEN 'complete' THEN 'The clinician completed this scheduled visit.'
        ELSE 'This scheduled visit was marked as a no-show.'
    END;

    IF v_visit.user_id IS NOT NULL AND v_actor_id IS DISTINCT FROM v_visit.user_id THEN
        PERFORM public.emit_canonical_notification(
            p_event_key => 'scheduled_visit:' || p_visit_id::TEXT
                || ':transition:' || v_transition_event_id::TEXT,
            p_recipient_user_id => v_visit.user_id,
            p_type => 'visit',
            p_title => v_notification_title,
            p_message => v_notification_message,
            p_priority => CASE WHEN v_action IN ('cancel', 'no_show') THEN 'high' ELSE 'normal' END,
            p_action_type => 'view_scheduled_visit',
            p_target_id => p_visit_id,
            p_action_data => jsonb_build_object('id', p_visit_id, 'visitId', p_visit_id),
            p_metadata => jsonb_build_object(
                'eventName', 'scheduled_visit.' || v_action,
                'visitId', p_visit_id,
                'transitionEventId', v_transition_event_id,
                'scheduledStartAt', v_visit.scheduled_start_at
            ),
            p_icon => 'calendar-outline',
            p_color => CASE WHEN v_action IN ('cancel', 'no_show') THEN 'warning' ELSE 'info' END
        );
    END IF;

    IF v_current_doctor_profile_id IS NOT NULL
       AND v_actor_id IS DISTINCT FROM v_current_doctor_profile_id THEN
        PERFORM public.emit_canonical_notification(
            p_event_key => 'scheduled_visit:' || p_visit_id::TEXT
                || ':transition:' || v_transition_event_id::TEXT,
            p_recipient_user_id => v_current_doctor_profile_id,
            p_type => 'visit',
            p_title => v_notification_title,
            p_message => v_notification_message,
            p_priority => CASE WHEN v_action IN ('cancel', 'no_show') THEN 'high' ELSE 'normal' END,
            p_action_type => 'view_scheduled_visit',
            p_target_id => p_visit_id,
            p_action_data => jsonb_build_object('id', p_visit_id, 'visitId', p_visit_id),
            p_metadata => jsonb_build_object(
                'eventName', 'scheduled_visit.' || v_action,
                'visitId', p_visit_id,
                'transitionEventId', v_transition_event_id,
                'scheduledStartAt', v_visit.scheduled_start_at
            ),
            p_icon => 'calendar-outline',
            p_color => CASE WHEN v_action IN ('cancel', 'no_show') THEN 'warning' ELSE 'info' END
        );
    END IF;

    IF v_action = 'reschedule'
       AND v_previous_doctor_profile_id IS NOT NULL
       AND v_previous_doctor_profile_id IS DISTINCT FROM v_current_doctor_profile_id
       AND v_actor_id IS DISTINCT FROM v_previous_doctor_profile_id THEN
        PERFORM public.emit_canonical_notification(
            p_event_key => 'scheduled_visit:' || p_visit_id::TEXT
                || ':transition:' || v_transition_event_id::TEXT || ':reassigned',
            p_recipient_user_id => v_previous_doctor_profile_id,
            p_type => 'visit',
            p_title => 'Visit reassigned',
            p_message => 'A rescheduled visit is no longer assigned to you.',
            p_priority => 'normal',
            p_action_type => 'view_scheduled_visit',
            p_target_id => p_visit_id,
            p_action_data => jsonb_build_object('id', p_visit_id, 'visitId', p_visit_id),
            p_metadata => jsonb_build_object(
                'eventName', 'scheduled_visit.reassigned',
                'visitId', p_visit_id,
                'transitionEventId', v_transition_event_id
            ),
            p_icon => 'calendar-outline',
            p_color => 'info'
        );
    END IF;

    RETURN to_jsonb(v_visit);
END;
$$;

CREATE OR REPLACE FUNCTION public.send_async_consult_message(
    p_room_id UUID,
    p_body TEXT,
    p_kind TEXT DEFAULT 'text',
    p_client_message_id TEXT DEFAULT NULL,
    p_metadata JSONB DEFAULT '{}'::JSONB,
    p_attachment_storage_path TEXT DEFAULT NULL,
    p_attachment_mime_type TEXT DEFAULT NULL,
    p_attachment_size_bytes BIGINT DEFAULT NULL,
    p_attachment_duration_ms INTEGER DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, storage
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_kind TEXT := LOWER(BTRIM(COALESCE(p_kind, 'text')));
    v_body TEXT := BTRIM(COALESCE(p_body, ''));
    v_client_message_id TEXT := NULLIF(BTRIM(COALESCE(p_client_message_id, '')), '');
    v_attachment_path TEXT := NULLIF(BTRIM(COALESCE(p_attachment_storage_path, '')), '');
    v_attachment_mime TEXT := LOWER(NULLIF(BTRIM(COALESCE(p_attachment_mime_type, '')), ''));
    v_sender_role TEXT;
    v_visit_id UUID;
    v_patient_id UUID;
    v_doctor_profile_id UUID;
    v_recipient_id UUID;
    v_room RECORD;
    v_message public.emergency_chat_messages%ROWTYPE;
    v_object_size BIGINT;
    v_object_mime TEXT;
BEGIN
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF p_room_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: consult room outside actor scope';
    END IF;

    IF v_kind NOT IN ('text', 'image', 'video') THEN
        RAISE EXCEPTION 'Unsupported consult message kind';
    END IF;

    IF char_length(v_body) < 1 OR char_length(v_body) > 1000 THEN
        RAISE EXCEPTION 'Message must be between 1 and 1000 characters';
    END IF;

    IF v_client_message_id IS NOT NULL AND char_length(v_client_message_id) > 120 THEN
        RAISE EXCEPTION 'Client message id cannot exceed 120 characters';
    END IF;

    IF p_metadata IS NULL
       OR jsonb_typeof(p_metadata) <> 'object'
       OR octet_length(p_metadata::TEXT) > 4096 THEN
        RAISE EXCEPTION 'Message metadata must be an object no larger than 4096 bytes';
    END IF;

    SELECT room.visit_id
    INTO v_visit_id
    FROM public.emergency_chat_rooms room
    WHERE room.id = p_room_id
      AND room.channel_type = 'telemedicine_async';

    IF NOT FOUND OR v_visit_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: consult room outside actor scope';
    END IF;

    SELECT visit.user_id, doctor.profile_id
    INTO v_patient_id, v_doctor_profile_id
    FROM public.visits visit
    LEFT JOIN public.doctors doctor ON doctor.id = visit.doctor_id
    WHERE visit.id = v_visit_id
      AND visit.care_mode = 'telemedicine_async'
      AND visit.request_id IS NULL
      AND visit.status IN ('upcoming', 'in_progress')
    FOR UPDATE OF visit;

    IF NOT FOUND
       OR (
           v_actor_id IS DISTINCT FROM v_patient_id
           AND (v_actor_id IS DISTINCT FROM v_doctor_profile_id OR public.p_is_departed_staff())
       ) THEN
        RAISE EXCEPTION 'Unauthorized: consult room outside actor scope';
    END IF;

    SELECT room.status, room.visit_id
    INTO v_room
    FROM public.emergency_chat_rooms room
    WHERE room.id = p_room_id
      AND room.channel_type = 'telemedicine_async'
      AND room.visit_id = v_visit_id
    FOR UPDATE;

    IF NOT FOUND OR v_room.status <> 'active' THEN
        RAISE EXCEPTION 'Consult room is not active';
    END IF;

    SELECT participant.role
    INTO v_sender_role
    FROM public.emergency_chat_participants participant
    WHERE participant.room_id = p_room_id
      AND participant.user_id = v_actor_id
      AND participant.left_at IS NULL
    FOR UPDATE;

    IF v_sender_role IS NULL THEN
        PERFORM public.ensure_async_consult_room(v_room.visit_id);

        SELECT participant.role
        INTO v_sender_role
        FROM public.emergency_chat_participants participant
        WHERE participant.room_id = p_room_id
          AND participant.user_id = v_actor_id
          AND participant.left_at IS NULL
        FOR UPDATE;
    END IF;

    IF v_sender_role IS NULL OR v_sender_role NOT IN ('patient', 'provider') THEN
        RAISE EXCEPTION 'Only the patient or assigned clinician can send consult messages';
    END IF;

    IF v_client_message_id IS NOT NULL THEN
        SELECT message.*
        INTO v_message
        FROM public.emergency_chat_messages message
        WHERE message.room_id = p_room_id
          AND message.sender_id = v_actor_id
          AND message.client_message_id = v_client_message_id
        LIMIT 1;

        IF v_message.id IS NOT NULL THEN
            IF v_message.kind IS DISTINCT FROM v_kind
               OR v_message.body IS DISTINCT FROM v_body
               OR v_message.metadata IS DISTINCT FROM p_metadata
               OR v_message.attachment_storage_path IS DISTINCT FROM v_attachment_path
               OR v_message.attachment_mime_type IS DISTINCT FROM v_attachment_mime
               OR v_message.attachment_size_bytes IS DISTINCT FROM p_attachment_size_bytes
               OR v_message.attachment_duration_ms IS DISTINCT FROM p_attachment_duration_ms
               OR v_message.ai_assisted IS DISTINCT FROM false THEN
                RAISE EXCEPTION 'Client message id was already used for another message';
            END IF;
            RETURN to_jsonb(v_message);
        END IF;
    END IF;

    IF v_kind = 'text' THEN
        IF v_attachment_path IS NOT NULL
           OR v_attachment_mime IS NOT NULL
           OR p_attachment_size_bytes IS NOT NULL
           OR p_attachment_duration_ms IS NOT NULL THEN
            RAISE EXCEPTION 'Text messages cannot include attachment fields';
        END IF;
    ELSE
        IF v_attachment_path IS NULL
           OR v_attachment_mime IS NULL
           OR p_attachment_size_bytes IS NULL THEN
            RAISE EXCEPTION 'Attachment path, MIME type, and size are required';
        END IF;

        IF v_attachment_path NOT LIKE (
            'telemedicine/' || p_room_id::TEXT || '/' || v_actor_id::TEXT || '/%'
        ) THEN
            RAISE EXCEPTION 'Attachment path does not belong to this room and sender';
        END IF;

        SELECT
            CASE
                WHEN COALESCE(object.metadata->>'size', '') ~ '^[0-9]+$'
                THEN (object.metadata->>'size')::BIGINT
                ELSE NULL
            END,
            LOWER(NULLIF(object.metadata->>'mimetype', ''))
        INTO v_object_size, v_object_mime
        FROM storage.objects object
        WHERE object.bucket_id = 'documents'
          AND object.name = v_attachment_path
        FOR SHARE;

        IF NOT FOUND OR v_object_size IS NULL OR v_object_size <> p_attachment_size_bytes THEN
            RAISE EXCEPTION 'Attachment object size could not be verified';
        END IF;

        IF v_object_mime IS NULL OR v_object_mime <> v_attachment_mime THEN
            RAISE EXCEPTION 'Attachment MIME type could not be verified';
        END IF;

        IF v_kind = 'image' THEN
            IF v_attachment_mime NOT IN ('image/jpeg', 'image/png', 'image/webp')
               OR p_attachment_size_bytes NOT BETWEEN 1 AND 10485760
               OR p_attachment_duration_ms IS NOT NULL THEN
                RAISE EXCEPTION 'Image attachment is outside the supported contract';
            END IF;
        ELSE
            IF v_attachment_mime NOT IN ('video/mp4', 'video/webm', 'video/quicktime')
               OR p_attachment_size_bytes NOT BETWEEN 1 AND 26214400
               OR p_attachment_duration_ms IS NULL
               OR p_attachment_duration_ms NOT BETWEEN 1 AND 30000 THEN
                RAISE EXCEPTION 'Video attachment is outside the supported contract';
            END IF;
        END IF;
    END IF;

    INSERT INTO public.emergency_chat_messages (
        room_id,
        sender_id,
        sender_role,
        kind,
        body,
        client_message_id,
        metadata,
        attachment_storage_path,
        attachment_mime_type,
        attachment_size_bytes,
        attachment_duration_ms,
        ai_assisted
    )
    VALUES (
        p_room_id,
        v_actor_id,
        v_sender_role,
        v_kind,
        v_body,
        v_client_message_id,
        p_metadata,
        v_attachment_path,
        v_attachment_mime,
        p_attachment_size_bytes,
        p_attachment_duration_ms,
        false
    )
    RETURNING * INTO v_message;

    UPDATE public.emergency_chat_rooms
    SET last_message_at = v_message.created_at,
        updated_at = NOW()
    WHERE id = p_room_id;

    UPDATE public.emergency_chat_participants
    SET last_read_message_id = v_message.id,
        last_read_at = v_message.created_at,
        updated_at = NOW()
    WHERE room_id = p_room_id
      AND user_id = v_actor_id
      AND left_at IS NULL;

    v_recipient_id := CASE
        WHEN v_actor_id = v_patient_id THEN v_doctor_profile_id
        ELSE v_patient_id
    END;

    IF v_recipient_id IS NOT NULL THEN
        PERFORM public.emit_canonical_notification(
            p_event_key => 'async_consult_message:' || v_message.id::TEXT || ':received',
            p_recipient_user_id => v_recipient_id,
            p_type => 'visit',
            p_title => 'New consult message',
            p_message => CASE v_kind
                WHEN 'image' THEN 'A new image was shared in your visit.'
                WHEN 'video' THEN 'A new video was shared in your visit.'
                ELSE 'A new message was sent in your visit.'
            END,
            p_priority => 'high',
            p_action_type => 'open_async_consult',
            p_target_id => v_visit_id,
            p_action_data => jsonb_build_object(
                'id', v_visit_id,
                'visitId', v_visit_id,
                'roomId', p_room_id,
                'messageId', v_message.id
            ),
            p_metadata => jsonb_build_object(
                'eventName', 'async_consult_message.received',
                'visitId', v_visit_id,
                'roomId', p_room_id,
                'messageId', v_message.id,
                'kind', v_kind
            ),
            p_icon => 'chatbubble-outline',
            p_color => 'info'
        );
    END IF;

    RETURN to_jsonb(v_message);
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_async_consult_room_read(
    p_room_id UUID,
    p_message_id UUID DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_message_id UUID := p_message_id;
    v_visit_id UUID;
    v_patient_id UUID;
    v_doctor_profile_id UUID;
    v_sender_role TEXT;
BEGIN
    IF v_actor_id IS NULL OR p_room_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: consult room outside actor scope';
    END IF;

    SELECT room.visit_id
    INTO v_visit_id
    FROM public.emergency_chat_rooms room
    WHERE room.id = p_room_id
      AND room.channel_type = 'telemedicine_async';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Consult room not found';
    END IF;

    SELECT visit.user_id, doctor.profile_id
    INTO v_patient_id, v_doctor_profile_id
    FROM public.visits visit
    LEFT JOIN public.doctors doctor ON doctor.id = visit.doctor_id
    WHERE visit.id = v_visit_id
      AND visit.care_mode = 'telemedicine_async'
      AND visit.request_id IS NULL
    FOR UPDATE OF visit;

    IF NOT FOUND
       OR (
           v_actor_id IS DISTINCT FROM v_patient_id
           AND (v_actor_id IS DISTINCT FROM v_doctor_profile_id OR public.p_is_departed_staff())
       ) THEN
        RAISE EXCEPTION 'Unauthorized: consult room outside actor scope';
    END IF;

    PERFORM 1
    FROM public.emergency_chat_rooms room
    WHERE room.id = p_room_id
      AND room.channel_type = 'telemedicine_async'
      AND room.visit_id = v_visit_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Consult room not found';
    END IF;

    SELECT participant.role
    INTO v_sender_role
    FROM public.emergency_chat_participants participant
    WHERE participant.room_id = p_room_id
      AND participant.user_id = v_actor_id
      AND participant.left_at IS NULL
    FOR UPDATE;

    IF v_sender_role IS NULL THEN
        PERFORM public.ensure_async_consult_room(v_visit_id);

        SELECT participant.role
        INTO v_sender_role
        FROM public.emergency_chat_participants participant
        WHERE participant.room_id = p_room_id
          AND participant.user_id = v_actor_id
          AND participant.left_at IS NULL
        FOR UPDATE;
    END IF;

    IF v_sender_role IS NULL OR v_sender_role NOT IN ('patient', 'provider') THEN
        RAISE EXCEPTION 'Only the patient or assigned clinician can update consult read state';
    END IF;

    IF v_message_id IS NULL THEN
        SELECT message.id
        INTO v_message_id
        FROM public.emergency_chat_messages message
        WHERE message.room_id = p_room_id
          AND message.deleted_at IS NULL
        ORDER BY message.created_at DESC
        LIMIT 1;
    ELSE
        PERFORM 1
        FROM public.emergency_chat_messages message
        WHERE message.id = v_message_id
          AND message.room_id = p_room_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Message does not belong to consult room';
        END IF;
    END IF;

    UPDATE public.emergency_chat_participants
    SET last_read_message_id = v_message_id,
        last_read_at = NOW(),
        updated_at = NOW()
    WHERE room_id = p_room_id
      AND user_id = v_actor_id
      AND left_at IS NULL;

    RETURN FOUND;
END;
$$;

CREATE OR REPLACE FUNCTION public.provision_console_organization(p_payload JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, storage
AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_profile public.profiles%ROWTYPE;
    v_org public.organizations%ROWTYPE;
    v_facility public.hospitals%ROWTYPE;
    v_claim public.organization_facility_claims%ROWTYPE;
    v_org_type TEXT := LOWER(BTRIM(COALESCE(p_payload->>'organizationType', '')));
    v_org_name TEXT := BTRIM(COALESCE(p_payload->>'organizationName', ''));
    v_registration_number TEXT := NULLIF(BTRIM(COALESCE(p_payload->>'registrationNumber', '')), '');
    v_address TEXT := BTRIM(COALESCE(p_payload->>'address', ''));
    v_city TEXT := BTRIM(COALESCE(p_payload->>'city', ''));
    v_state TEXT := BTRIM(COALESCE(p_payload->>'state', ''));
    v_phone TEXT := NULLIF(BTRIM(COALESCE(p_payload->>'phone', '')), '');
    v_contact_email TEXT;
    v_full_address TEXT;
    v_latitude DOUBLE PRECISION;
    v_longitude DOUBLE PRECISION;
    v_existing_facility_text TEXT := NULLIF(BTRIM(COALESCE(p_payload->>'existingFacilityId', '')), '');
    v_existing_facility_id UUID;
    v_claim_note TEXT := NULLIF(BTRIM(COALESCE(p_payload->>'claimNote', '')), '');
    v_documents JSONB := COALESCE(p_payload->'documents', '[]'::JSONB);
    v_document JSONB;
    v_document_path TEXT;
    v_document_type TEXT;
    v_original_name TEXT;
    v_mime_type TEXT;
    v_size_text TEXT;
    v_size_bytes BIGINT;
    v_wallet_ready BOOLEAN;
    v_evidence_count INTEGER;
    v_inserted_count INTEGER;
    v_new_evidence_count INTEGER := 0;
BEGIN
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    -- Post-registration evidence is explicit, never inferred from the founder's first facility.
    -- Keep this in the existing evidence writer; never reopen operational verification on upload.
    IF p_payload->>'action' = 'append_verification_evidence' THEN
        DECLARE
            v_target_org UUID;
            v_target_facility UUID;
            v_existing public.organization_verification_documents%ROWTYPE;
            v_receipts JSONB := '[]'::JSONB;
        BEGIN
            IF NOT (p_payload ? 'organizationId' AND p_payload ? 'facilityId')
               OR jsonb_typeof(p_payload->'organizationId') IS DISTINCT FROM 'string'
               OR jsonb_typeof(p_payload->'facilityId') NOT IN ('string','null') THEN
                RAISE EXCEPTION 'EVIDENCE_TARGET_REQUIRED';
            END IF;
            BEGIN
                v_target_org := (p_payload->>'organizationId')::UUID;
                v_target_facility := (p_payload->>'facilityId')::UUID;
            EXCEPTION WHEN invalid_text_representation THEN
                RAISE EXCEPTION 'EVIDENCE_TARGET_INVALID';
            END;
            IF v_target_org IS NULL THEN RAISE EXCEPTION 'EVIDENCE_TARGET_REQUIRED'; END IF;

            -- Resolve actor and serialize role changes. Acquire the lifecycle lock before
            -- organization/facility row locks, matching the existing hospital receiver.
            PERFORM pg_advisory_xact_lock(hashtextextended(v_actor_id::TEXT, 0));
            SELECT * INTO v_profile FROM public.profiles WHERE id=v_actor_id FOR UPDATE;
            IF NOT FOUND OR v_profile.role IS DISTINCT FROM 'org_admin'
               OR v_profile.organization_id IS DISTINCT FROM v_target_org
               OR v_profile.onboarding_status IS DISTINCT FROM 'complete' THEN
                RAISE EXCEPTION 'EVIDENCE_SCOPE_FORBIDDEN';
            END IF;
            IF v_target_facility IS NOT NULL THEN
                PERFORM public._retirement_lock_hospitals(ARRAY[v_target_facility]);
            END IF;
            SELECT * INTO v_org FROM public.organizations WHERE id=v_target_org FOR UPDATE;
            IF NOT FOUND OR v_org.is_active IS NOT TRUE
               OR v_org.verification_status IS DISTINCT FROM 'verified' THEN
                RAISE EXCEPTION 'EVIDENCE_VERIFIED_ORGANIZATION_REQUIRED';
            END IF;
            IF v_target_facility IS NOT NULL THEN
                SELECT * INTO v_facility FROM public.hospitals WHERE id=v_target_facility FOR UPDATE;
                IF NOT FOUND OR v_facility.organization_id IS DISTINCT FROM v_target_org
                   OR v_facility.retired_at IS NOT NULL OR v_facility.verified IS NOT TRUE
                   OR v_facility.verification_status IS DISTINCT FROM 'verified' THEN
                    RAISE EXCEPTION 'EVIDENCE_FACILITY_UNAVAILABLE';
                END IF;
            END IF;
            IF jsonb_typeof(v_documents) IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'DOCUMENTS_INVALID';
            END IF;
            IF jsonb_array_length(v_documents) NOT BETWEEN 1 AND 3 THEN
                RAISE EXCEPTION 'DOCUMENTS_INVALID';
            END IF;
            FOR v_document IN SELECT value FROM jsonb_array_elements(v_documents) LOOP
                v_document_path := BTRIM(COALESCE(v_document->>'storagePath', ''));
                v_document_type := LOWER(BTRIM(COALESCE(v_document->>'documentType', 'other')));
                v_original_name := BTRIM(COALESCE(v_document->>'originalName', ''));
                IF v_document_type NOT IN ('registration','license','identity','other')
                   OR LENGTH(v_original_name) NOT BETWEEN 1 AND 180
                   OR v_document_path NOT LIKE 'onboarding/' || v_actor_id::TEXT || '/%'
                   OR POSITION('..' IN v_document_path) > 0
                   OR LOWER(storage.extension(v_document_path)) NOT IN ('pdf','jpg','jpeg','png') THEN
                    RAISE EXCEPTION 'DOCUMENT_METADATA_INVALID';
                END IF;
                -- Never trust payload MIME/size. Lock the stored object during attachment.
                SELECT LOWER(o.metadata->>'mimetype'), o.metadata->>'size'
                  INTO v_mime_type, v_size_text FROM storage.objects o
                 WHERE o.bucket_id='documents' AND o.name=v_document_path FOR SHARE;
                IF NOT FOUND OR v_mime_type IS NULL OR v_size_text IS NULL
                   OR v_size_text !~ '^[0-9]{1,8}$' THEN
                    RAISE EXCEPTION 'DOCUMENT_FILE_INVALID';
                END IF;
                v_size_bytes := v_size_text::BIGINT;
                IF v_size_bytes NOT BETWEEN 1 AND 10485760
                   OR v_mime_type IS DISTINCT FROM (CASE LOWER(storage.extension(v_document_path))
                       WHEN 'pdf' THEN 'application/pdf' WHEN 'jpg' THEN 'image/jpeg'
                       WHEN 'jpeg' THEN 'image/jpeg' WHEN 'png' THEN 'image/png' END) THEN
                    RAISE EXCEPTION 'DOCUMENT_FILE_INVALID';
                END IF;
                INSERT INTO public.organization_verification_documents(
                    organization_id, facility_id, facility_claim_id, uploaded_by,
                    document_type, storage_path, original_name, mime_type, size_bytes)
                VALUES(v_target_org,v_target_facility,NULL,v_actor_id,v_document_type,
                       v_document_path,v_original_name,v_mime_type,v_size_bytes)
                ON CONFLICT(storage_path) DO NOTHING;
                GET DIAGNOSTICS v_inserted_count = ROW_COUNT;
                v_new_evidence_count := v_new_evidence_count + v_inserted_count;
                SELECT * INTO v_existing FROM public.organization_verification_documents
                    WHERE storage_path=v_document_path;
                IF NOT FOUND OR v_existing.organization_id IS DISTINCT FROM v_target_org
                   OR v_existing.facility_id IS DISTINCT FROM v_target_facility
                   OR v_existing.facility_claim_id IS NOT NULL
                   OR v_existing.uploaded_by IS DISTINCT FROM v_actor_id
                   OR v_existing.document_type IS DISTINCT FROM v_document_type
                   OR v_existing.original_name IS DISTINCT FROM v_original_name
                   OR v_existing.mime_type IS DISTINCT FROM v_mime_type
                   OR v_existing.size_bytes IS DISTINCT FROM v_size_bytes THEN
                    RAISE EXCEPTION 'DOCUMENT_ALREADY_ASSIGNED';
                END IF;
                IF NOT v_receipts @> jsonb_build_array(jsonb_build_object('documentId',v_existing.id)) THEN
                    v_receipts := v_receipts || jsonb_build_array(jsonb_build_object(
                       'documentId',v_existing.id,'storagePath',v_existing.storage_path,
                       'reviewStatus',v_existing.review_status));
                END IF;
            END LOOP;
            RETURN jsonb_build_object('outcome','evidence_submitted',
                'organizationId',v_target_org,'facilityId',v_target_facility,
                'insertedCount',v_new_evidence_count,'documents',v_receipts);
        END;
    END IF;

    IF v_existing_facility_text IS NOT NULL THEN
        IF v_existing_facility_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
            RAISE EXCEPTION 'FACILITY_SELECTION_INVALID';
        END IF;
        v_existing_facility_id := v_existing_facility_text::UUID;
    END IF;

    IF v_claim_note IS NOT NULL AND LENGTH(v_claim_note) > 1000 THEN
        RAISE EXCEPTION 'CLAIM_NOTE_INVALID';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended(v_actor_id::TEXT, 0));

    SELECT * INTO v_profile
    FROM public.profiles
    WHERE id = v_actor_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PROFILE_NOT_READY';
    END IF;

    IF v_profile.organization_id IS NOT NULL THEN
        SELECT * INTO v_org
        FROM public.organizations
        WHERE id = v_profile.organization_id
          AND created_by = v_actor_id;

        IF NOT FOUND OR v_profile.role <> 'org_admin' THEN
            RAISE EXCEPTION 'ACCOUNT_ALREADY_SCOPED';
        END IF;

        SELECT * INTO v_facility
        FROM public.hospitals
        WHERE organization_id = v_org.id
        ORDER BY (org_admin_id = v_actor_id) DESC, created_at ASC
        LIMIT 1;

        IF NOT FOUND THEN
            SELECT * INTO v_claim
            FROM public.organization_facility_claims
            WHERE organization_id = v_org.id
            ORDER BY created_at ASC
            LIMIT 1;

            IF FOUND THEN
                SELECT * INTO v_facility
                FROM public.hospitals
                WHERE id = v_claim.facility_id;
            END IF;
        END IF;
    ELSE
        IF v_profile.role NOT IN ('patient', 'viewer')
           OR COALESCE(v_profile.onboarding_status, '') NOT IN ('pending', 'skipped') THEN
            RAISE EXCEPTION 'REGISTRATION_NOT_ELIGIBLE';
        END IF;

        IF COALESCE((p_payload->>'termsAccepted')::BOOLEAN, false) IS NOT TRUE THEN
            RAISE EXCEPTION 'TERMS_REQUIRED';
        END IF;

        IF v_org_type NOT IN ('hospital', 'clinic', 'ambulance_service') THEN
            RAISE EXCEPTION 'ORGANIZATION_TYPE_INVALID';
        END IF;

        IF v_existing_facility_id IS NOT NULL
           AND v_org_type NOT IN ('hospital', 'clinic') THEN
            RAISE EXCEPTION 'FACILITY_SELECTION_INVALID';
        END IF;

        IF LENGTH(v_org_name) < 2 OR LENGTH(v_org_name) > 160 THEN
            RAISE EXCEPTION 'ORGANIZATION_NAME_INVALID';
        END IF;

        IF LENGTH(v_address) < 4 OR LENGTH(v_address) > 240
           OR LENGTH(v_city) < 2 OR LENGTH(v_city) > 80
           OR LENGTH(v_state) < 2 OR LENGTH(v_state) > 80 THEN
            RAISE EXCEPTION 'ORGANIZATION_ADDRESS_INVALID';
        END IF;

        IF v_registration_number IS NOT NULL AND LENGTH(v_registration_number) > 80 THEN
            RAISE EXCEPTION 'REGISTRATION_NUMBER_INVALID';
        END IF;

        IF v_phone IS NOT NULL AND LENGTH(v_phone) > 40 THEN
            RAISE EXCEPTION 'PHONE_INVALID';
        END IF;

        v_contact_email := NULLIF(BTRIM(COALESCE(p_payload->>'contactEmail', v_profile.email, '')), '');
        IF v_contact_email IS NULL OR LENGTH(v_contact_email) > 254 OR POSITION('@' IN v_contact_email) = 0 THEN
            RAISE EXCEPTION 'CONTACT_EMAIL_INVALID';
        END IF;

        IF NULLIF(p_payload->>'latitude', '') IS NOT NULL THEN
            v_latitude := (p_payload->>'latitude')::DOUBLE PRECISION;
            IF v_latitude < -90 OR v_latitude > 90 THEN
                RAISE EXCEPTION 'LATITUDE_INVALID';
            END IF;
        END IF;

        IF NULLIF(p_payload->>'longitude', '') IS NOT NULL THEN
            v_longitude := (p_payload->>'longitude')::DOUBLE PRECISION;
            IF v_longitude < -180 OR v_longitude > 180 THEN
                RAISE EXCEPTION 'LONGITUDE_INVALID';
            END IF;
        END IF;

        IF (v_latitude IS NULL) <> (v_longitude IS NULL) THEN
            RAISE EXCEPTION 'LOCATION_INCOMPLETE';
        END IF;

        IF v_registration_number IS NOT NULL AND EXISTS (
            SELECT 1
            FROM public.organizations organization
            WHERE LOWER(organization.registration_number) = LOWER(v_registration_number)
              AND organization.verification_status <> 'rejected'
        ) THEN
            RAISE EXCEPTION 'REGISTRATION_NUMBER_EXISTS';
        END IF;

        v_full_address := CONCAT_WS(', ', v_address, v_city, v_state);

        IF v_existing_facility_id IS NOT NULL THEN
            PERFORM pg_advisory_xact_lock(hashtextextended(v_existing_facility_id::TEXT, 1));

            SELECT * INTO v_facility
            FROM public.hospitals
            WHERE id = v_existing_facility_id
            FOR UPDATE;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'FACILITY_SELECTION_NOT_FOUND';
            END IF;

            IF v_facility.organization_id IS NOT NULL THEN
                RAISE EXCEPTION 'FACILITY_ALREADY_OWNED';
            END IF;

            IF EXISTS (
                SELECT 1
                FROM public.organization_facility_claims claim
                WHERE claim.facility_id = v_existing_facility_id
                  AND claim.status IN ('pending', 'changes_requested', 'approved')
            ) THEN
                RAISE EXCEPTION 'FACILITY_CLAIM_ALREADY_ACTIVE';
            END IF;
        ELSIF v_org_type IN ('hospital', 'clinic') AND EXISTS (
            SELECT 1
            FROM public.hospitals hospital
            WHERE LOWER(BTRIM(hospital.name)) = LOWER(v_org_name)
              AND LOWER(BTRIM(hospital.address)) = LOWER(v_full_address)
        ) THEN
            RAISE EXCEPTION 'FACILITY_ALREADY_EXISTS';
        END IF;

        INSERT INTO public.organizations (
            name,
            organization_type,
            registration_number,
            contact_email,
            contact_phone,
            address,
            city,
            state,
            verification_status,
            created_by,
            is_active
        ) VALUES (
            v_org_name,
            v_org_type,
            v_registration_number,
            v_contact_email,
            v_phone,
            v_address,
            v_city,
            v_state,
            'pending',
            v_actor_id,
            true
        )
        RETURNING * INTO v_org;

        IF v_org_type IN ('hospital', 'clinic') THEN
            IF v_existing_facility_id IS NOT NULL THEN
                INSERT INTO public.organization_facility_claims (
                    organization_id,
                    facility_id,
                    submitted_by,
                    status,
                    claim_note
                ) VALUES (
                    v_org.id,
                    v_existing_facility_id,
                    v_actor_id,
                    'pending',
                    v_claim_note
                )
                RETURNING * INTO v_claim;
            ELSE
                INSERT INTO public.hospitals (
                    name,
                    address,
                    phone,
                    type,
                    latitude,
                    longitude,
                    verified,
                    verification_status,
                    status,
                    org_admin_id,
                    organization_id,
                    provider_type,
                    emergency_eligible,
                    booking_eligible,
                    provider_source
                ) VALUES (
                    v_org_name,
                    v_full_address,
                    v_phone,
                    CASE WHEN v_org_type = 'clinic' THEN 'clinic' ELSE 'standard' END,
                    v_latitude,
                    v_longitude,
                    false,
                    'pending',
                    'available',
                    v_actor_id,
                    v_org.id,
                    v_org_type,
                    v_org_type = 'hospital',
                    true,
                    'manual_seed'
                )
                RETURNING * INTO v_facility;
            END IF;
        END IF;

        UPDATE public.profiles
        SET role = 'org_admin',
            provider_type = v_org_type,
            organization_id = v_org.id,
            organization_name = v_org.name,
            onboarding_status = 'complete',
            updated_at = NOW()
        WHERE id = v_actor_id
        RETURNING * INTO v_profile;
    END IF;

    IF v_existing_facility_id IS NOT NULL
       AND v_facility.id IS DISTINCT FROM v_existing_facility_id THEN
        RAISE EXCEPTION 'FACILITY_SELECTION_CONFLICT';
    END IF;

    IF jsonb_typeof(v_documents) <> 'array' OR jsonb_array_length(v_documents) > 3 THEN
        RAISE EXCEPTION 'DOCUMENTS_INVALID';
    END IF;

    FOR v_document IN SELECT value FROM jsonb_array_elements(v_documents)
    LOOP
        v_document_path := BTRIM(COALESCE(v_document->>'storagePath', ''));
        v_document_type := LOWER(BTRIM(COALESCE(v_document->>'documentType', 'other')));
        v_original_name := BTRIM(COALESCE(v_document->>'originalName', ''));

        IF v_document_type NOT IN ('registration', 'license', 'identity', 'other')
           OR LENGTH(v_original_name) < 1 OR LENGTH(v_original_name) > 180
           OR v_document_path NOT LIKE 'onboarding/' || v_actor_id::TEXT || '/%'
           OR POSITION('..' IN v_document_path) > 0
           OR LOWER(storage.extension(v_document_path)) NOT IN ('pdf', 'jpg', 'jpeg', 'png') THEN
            RAISE EXCEPTION 'DOCUMENT_METADATA_INVALID';
        END IF;

        SELECT
            LOWER(COALESCE(object.metadata->>'mimetype', v_document->>'mimeType', '')),
            COALESCE(object.metadata->>'size', v_document->>'sizeBytes')
        INTO v_mime_type, v_size_text
        FROM storage.objects object
        WHERE object.bucket_id = 'documents'
          AND object.name = v_document_path
        LIMIT 1 FOR SHARE;

        IF NOT FOUND OR v_size_text !~ '^[0-9]+$' THEN
            RAISE EXCEPTION 'DOCUMENT_NOT_FOUND';
        END IF;

        v_size_bytes := v_size_text::BIGINT;
        IF v_mime_type NOT IN ('application/pdf', 'image/jpeg', 'image/png')
           OR v_size_bytes < 1 OR v_size_bytes > 10485760 THEN
            RAISE EXCEPTION 'DOCUMENT_FILE_INVALID';
        END IF;

        INSERT INTO public.organization_verification_documents (
            organization_id,
            facility_id,
            facility_claim_id,
            uploaded_by,
            document_type,
            storage_path,
            original_name,
            mime_type,
            size_bytes
        ) VALUES (
            v_org.id,
            v_facility.id,
            v_claim.id,
            v_actor_id,
            v_document_type,
            v_document_path,
            v_original_name,
            v_mime_type,
            v_size_bytes
        )
        ON CONFLICT (storage_path) DO NOTHING;

        GET DIAGNOSTICS v_inserted_count = ROW_COUNT;
        v_new_evidence_count := v_new_evidence_count + v_inserted_count;
    END LOOP;

    IF v_new_evidence_count > 0 THEN
        IF v_claim.status = 'changes_requested' THEN
            UPDATE public.organization_facility_claims
            SET status = 'pending',
                review_note = NULL,
                reviewed_at = NULL,
                reviewed_by = NULL,
                updated_at = NOW()
            WHERE id = v_claim.id
            RETURNING * INTO v_claim;
        END IF;

        IF v_org.verification_status = 'changes_requested' THEN
            UPDATE public.organizations
            SET verification_status = 'pending',
                rejection_reason = NULL,
                verified_at = NULL,
                verified_by = NULL,
                updated_at = NOW()
            WHERE id = v_org.id
            RETURNING * INTO v_org;
        END IF;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM public.organization_wallets wallet
        WHERE wallet.organization_id = v_org.id
    ) INTO v_wallet_ready;

    SELECT COUNT(*)::INTEGER INTO v_evidence_count
    FROM public.organization_verification_documents evidence
    WHERE evidence.organization_id = v_org.id;

    IF NOT v_wallet_ready THEN
        RAISE EXCEPTION 'WALLET_NOT_INITIALIZED';
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'provisioningVerified', true,
        'authUserId', v_actor_id,
        'profileId', v_actor_id,
        'role', 'org_admin',
        'user', jsonb_build_object(
            'id', v_actor_id,
            'display_id', v_profile.display_id
        ),
        'organization', jsonb_build_object(
            'id', v_org.id,
            'display_id', v_org.display_id,
            'name', v_org.name,
            'type', v_org.organization_type,
            'walletState', 'ready',
            'verificationStatus', v_org.verification_status
        ),
        'facility', CASE WHEN v_facility.id IS NULL THEN NULL ELSE jsonb_build_object(
            'id', v_facility.id,
            'display_id', v_facility.display_id,
            'verificationStatus', v_facility.verification_status,
            'dispatchEligible', v_facility.dispatch_eligible,
            'ownershipState', CASE
                WHEN v_facility.organization_id = v_org.id THEN 'owned'
                WHEN v_claim.id IS NOT NULL THEN 'claim_pending'
                ELSE 'unowned'
            END
        ) END,
        'claim', CASE WHEN v_claim.id IS NULL THEN NULL ELSE jsonb_build_object(
            'id', v_claim.id,
            'facilityId', v_claim.facility_id,
            'status', v_claim.status
        ) END,
        'verification', jsonb_build_object(
            'lane', 'organization',
            'status', v_org.verification_status
        ),
        'evidence', jsonb_build_object(
            'count', v_evidence_count,
            'status', CASE WHEN v_evidence_count > 0 THEN 'submitted' ELSE 'not_submitted' END
        )
    );
END;
$$;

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
      FROM storage.objects o WHERE o.bucket_id='documents' AND o.name=v_path FOR SHARE;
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

-- BEGIN SCOPED STAFF DEPARTURE (source-only candidate)
CREATE OR REPLACE FUNCTION public.depart_organization_staff(
    p_target_profile_id UUID, p_expected_organization_id UUID, p_expected_updated_at TIMESTAMPTZ
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_actor public.profiles%ROWTYPE;
    v_target public.profiles%ROWTYPE;
    v_doctor public.doctors%ROWTYPE;
    v_at TIMESTAMPTZ := NOW();
BEGIN
    SELECT * INTO v_actor FROM public.profiles WHERE id = auth.uid() FOR UPDATE;
    IF NOT FOUND OR COALESCE(v_actor.role,'') NOT IN ('admin','org_admin')
       OR p_expected_organization_id IS NULL
       OR (v_actor.role = 'org_admin' AND v_actor.organization_id IS DISTINCT FROM p_expected_organization_id)
       OR p_target_profile_id = auth.uid() THEN
        RAISE EXCEPTION 'STAFF_DEPARTURE_NOT_AUTHORIZED' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_target FROM public.profiles WHERE id = p_target_profile_id FOR UPDATE;
    IF NOT FOUND OR v_target.organization_id IS DISTINCT FROM p_expected_organization_id
       OR COALESCE(v_target.role,'') NOT IN ('provider','dispatcher','viewer')
       OR v_target.staff_departed_at IS NOT NULL THEN
        RAISE EXCEPTION 'STAFF_DEPARTURE_NOT_AUTHORIZED' USING ERRCODE = '42501';
    END IF;
    IF p_expected_updated_at IS NULL OR v_target.updated_at IS DISTINCT FROM p_expected_updated_at THEN
        RAISE EXCEPTION 'STAFF_DEPARTURE_REFRESH_REQUIRED';
    END IF;
    SELECT * INTO v_doctor FROM public.doctors WHERE profile_id = v_target.id FOR UPDATE;
    IF v_doctor.hospital_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.hospitals WHERE id = v_doctor.hospital_id
        AND organization_id = p_expected_organization_id
    ) THEN
        RAISE EXCEPTION 'STAFF_DEPARTURE_FACILITY_SCOPE_MISMATCH';
    END IF;
    IF v_target.assigned_ambulance_id IS NOT NULL
       OR COALESCE(v_doctor.current_patients,0) > 0
       OR EXISTS (SELECT 1 FROM public.ambulance_staff_assignments WHERE responder_id=v_target.id AND status='active')
       OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE responder_id=v_target.id AND status IN ('offered','accepted','arrived'))
       OR EXISTS (SELECT 1 FROM public.emergency_requests
                  WHERE (responder_id=v_target.id OR assigned_doctor_id=v_doctor.id)
                    AND status NOT IN ('completed','cancelled'))
       OR EXISTS (SELECT 1 FROM public.emergency_doctor_assignments WHERE doctor_id=v_doctor.id AND status IN ('assigned','accepted'))
       OR EXISTS (SELECT 1 FROM public.visits WHERE doctor_id=v_doctor.id AND status IN ('upcoming','in_progress'))
       OR EXISTS (SELECT 1 FROM public.doctor_schedules
                  WHERE doctor_id=v_doctor.id AND is_available IS TRUE
                    AND date >= CURRENT_DATE - 1) THEN
        RAISE EXCEPTION 'STAFF_DEPARTURE_RESOLVE_ACTIVE_OBLIGATIONS';
    END IF;

    UPDATE public.profiles SET role='patient', provider_type=NULL,
        organization_id=NULL, organization_name=NULL, assigned_ambulance_id=NULL,
        staff_departed_at=v_at, updated_at=v_at WHERE id=v_target.id;
    UPDATE public.doctors SET status='off_duty', is_available=false, is_on_call=false,
        updated_at=v_at WHERE id=v_doctor.id;
    INSERT INTO public.admin_audit_log(admin_id,action,details)
    VALUES(v_actor.id,'staff_departure',jsonb_build_object(
        'profile_id',v_target.id,'organization_id',p_expected_organization_id,
        'doctor_id',v_doctor.id,'previous_role',v_target.role,
        'previous_provider_type',v_target.provider_type,'previous_display_id',v_target.display_id,
        'departed_at',v_at));
    RETURN jsonb_build_object('success',true,'profile_id',v_target.id,'staff_departed_at',v_at);
END;
$$;
REVOKE ALL ON FUNCTION public.depart_organization_staff(UUID, UUID, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.depart_organization_staff(UUID, UUID, TIMESTAMPTZ) TO authenticated;

-- A departed identity may still edit ordinary personal account fields.
CREATE OR REPLACE FUNCTION public.guard_departed_staff_profile()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.staff_departed_at IS NOT NULL THEN
            RAISE EXCEPTION 'STAFF_HISTORY_PRESERVATION_REQUIRED';
        END IF;
        RETURN OLD;
    END IF;
    IF OLD.staff_departed_at IS NOT NULL AND (
        NEW.staff_departed_at IS DISTINCT FROM OLD.staff_departed_at
        OR NEW.role IS DISTINCT FROM 'patient'
        OR NEW.provider_type IS NOT NULL OR NEW.organization_id IS NOT NULL
        OR NEW.assigned_ambulance_id IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'STAFF_REHIRE_REQUIRES_APPROVED_CONTINUITY_WORKFLOW';
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS guard_departed_staff_profile ON public.profiles;
CREATE TRIGGER guard_departed_staff_profile BEFORE UPDATE OR DELETE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_profile();

CREATE OR REPLACE FUNCTION public.guard_departed_doctor()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF EXISTS (SELECT 1 FROM public.profiles WHERE id=OLD.profile_id AND staff_departed_at IS NOT NULL) THEN
            RAISE EXCEPTION 'STAFF_HISTORY_PRESERVATION_REQUIRED';
        END IF;
        RETURN OLD;
    END IF;
    IF EXISTS (SELECT 1 FROM public.profiles WHERE id=NEW.profile_id AND staff_departed_at IS NOT NULL) THEN
        IF TG_OP = 'INSERT' THEN
            RAISE EXCEPTION 'STAFF_DEPARTED';
        END IF;
        IF NEW.hospital_id IS DISTINCT FROM OLD.hospital_id OR NEW.status IS DISTINCT FROM 'off_duty'
            OR NEW.is_available IS DISTINCT FROM false OR NEW.is_on_call IS DISTINCT FROM false THEN
            RAISE EXCEPTION 'STAFF_DEPARTED';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS guard_departed_doctor ON public.doctors;
CREATE TRIGGER guard_departed_doctor BEFORE INSERT OR UPDATE OR DELETE ON public.doctors
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_doctor();

-- Active assignment writers serialize with departure through existing identity
-- rows. Terminal history remains writable by its original authorized lifecycle.
CREATE OR REPLACE FUNCTION public.guard_departed_staff_assignment()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_profile UUID;
    v_doctor UUID;
    v_departed TIMESTAMPTZ;

BEGIN
    CASE TG_TABLE_NAME
    WHEN 'doctor_schedules' THEN
        IF COALESCE(NEW.is_available,false) THEN v_doctor := NEW.doctor_id; END IF;
    WHEN 'visits' THEN
        IF NEW.status IN ('upcoming','in_progress') THEN v_doctor := NEW.doctor_id; END IF;
    WHEN 'emergency_doctor_assignments' THEN
        IF NEW.status IN ('assigned','accepted') THEN v_doctor := NEW.doctor_id; END IF;
    WHEN 'emergency_requests' THEN
        IF NEW.status NOT IN ('completed','cancelled') THEN
            v_doctor := NEW.assigned_doctor_id;
            v_profile := NEW.responder_id;
        END IF;
    WHEN 'emergency_responder_assignments' THEN
        IF NEW.status IN ('offered','accepted','arrived') THEN v_profile := NEW.responder_id; END IF;
    WHEN 'ambulance_staff_assignments' THEN
        IF NEW.status='active' THEN v_profile := NEW.responder_id; END IF;
    ELSE
        RAISE EXCEPTION 'unexpected departure guard target';
    END CASE;
    IF v_doctor IS NOT NULL THEN
        -- Same lock used by existing scheduled-care and emergency assignment authorities.
        PERFORM 1 FROM public.doctors WHERE id=v_doctor FOR UPDATE;
        IF EXISTS (SELECT 1 FROM public.doctors d JOIN public.profiles p ON p.id=d.profile_id
                   WHERE d.id=v_doctor AND p.staff_departed_at IS NOT NULL) THEN
            RAISE EXCEPTION 'STAFF_DEPARTED';
        END IF;
    END IF;
    IF v_profile IS NOT NULL THEN
        SELECT staff_departed_at INTO v_departed FROM public.profiles WHERE id=v_profile FOR UPDATE;
        IF v_departed IS NOT NULL THEN RAISE EXCEPTION 'STAFF_DEPARTED'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS guard_departure_assignment ON public.doctor_schedules;
CREATE TRIGGER guard_departure_assignment BEFORE INSERT OR UPDATE ON public.doctor_schedules
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_assignment();
DROP TRIGGER IF EXISTS guard_departure_assignment ON public.visits;
CREATE TRIGGER guard_departure_assignment BEFORE INSERT OR UPDATE ON public.visits
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_assignment();
DROP TRIGGER IF EXISTS guard_departure_assignment ON public.emergency_doctor_assignments;
CREATE TRIGGER guard_departure_assignment BEFORE INSERT OR UPDATE ON public.emergency_doctor_assignments
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_assignment();
DROP TRIGGER IF EXISTS guard_departure_assignment ON public.emergency_requests;
CREATE TRIGGER guard_departure_assignment BEFORE INSERT OR UPDATE ON public.emergency_requests
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_assignment();
DROP TRIGGER IF EXISTS guard_departure_assignment ON public.emergency_responder_assignments;
CREATE TRIGGER guard_departure_assignment BEFORE INSERT OR UPDATE ON public.emergency_responder_assignments
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_assignment();
DROP TRIGGER IF EXISTS guard_departure_assignment ON public.ambulance_staff_assignments;
CREATE TRIGGER guard_departure_assignment BEFORE INSERT OR UPDATE ON public.ambulance_staff_assignments
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_assignment();



-- BEGIN SUPPORT_TICKET_STATUS_NOTIFICATION
-- The owner authority guard runs before this producer. Status changes belong
-- to support operators; edits, assignment, new submissions and deleted owners
-- are not lifecycle notifications.
CREATE OR REPLACE FUNCTION public.notify_support_ticket_status_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public
AS $support_notification$
DECLARE
    v_title text;
    v_message text;
BEGIN
    IF NEW.status IS NOT DISTINCT FROM OLD.status
       OR NEW.user_id IS NULL
       OR NEW.user_id IS DISTINCT FROM OLD.user_id
       OR NEW.id IS DISTINCT FROM OLD.id THEN
        RETURN NEW;
    END IF;
    CASE NEW.status
        WHEN 'in_progress' THEN
            v_title := 'Support is on it';
            v_message := 'Your support request is being reviewed.';
        WHEN 'resolved' THEN
            v_title := 'Support request resolved';
            v_message := 'Your support request has been marked resolved.';
        WHEN 'closed' THEN
            v_title := 'Support request closed';
            v_message := 'Your support request has been closed.';
        WHEN 'open' THEN
            v_title := 'Support request reopened';
            v_message := 'Your support request is open again.';
        ELSE RETURN NEW;
    END CASE;
    PERFORM public.emit_canonical_notification(
        'support_ticket:' || NEW.id || ':status:' || NEW.status || ':' ||
            (EXTRACT(EPOCH FROM NEW.updated_at) * 1000000)::bigint,
        NEW.user_id, 'support', v_title, v_message, 'normal', 'view_ticket', NEW.id,
        jsonb_build_object('id', NEW.id, 'ticketId', NEW.id),
        jsonb_build_object('eventName', 'support.status.' || NEW.status,
            'ticketId', NEW.id, 'status', NEW.status),
        'headset-outline', CASE WHEN NEW.status = 'resolved' THEN 'success' ELSE 'info' END
    );
    RETURN NEW;
END;
$support_notification$;
REVOKE ALL ON FUNCTION public.notify_support_ticket_status_change() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS on_support_ticket_status_notification ON public.support_tickets;
CREATE TRIGGER on_support_ticket_status_notification
AFTER UPDATE OF status ON public.support_tickets
FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION public.notify_support_ticket_status_change();


-- Existing organization payout workflow: reserve spendable balance before calling Stripe.
-- The existing ledger is the durable request/receipt; no new payment or wallet entity.
CREATE OR REPLACE FUNCTION public.reserve_organization_payout(
    p_actor_id UUID,
    p_organization_id UUID,
    p_request_id UUID,
    p_amount NUMERIC,
    p_currency TEXT
)
RETURNS JSONB AS $$
DECLARE
    v_wallet public.organization_wallets%ROWTYPE;
    v_account TEXT;
    v_key TEXT := 'ivisit:payout:request:' || p_request_id::TEXT;
    v_currency TEXT := UPPER(BTRIM(COALESCE(p_currency, '')));
    v_existing public.wallet_ledger%ROWTYPE;
BEGIN
    IF COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::JSONB->>'role', '') <> 'service_role' THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;
    -- USD is the existing Console payout contract; avoid silently treating other minor units as cents.
    IF p_actor_id IS NULL OR p_organization_id IS NULL OR p_request_id IS NULL
       OR p_amount IS NULL OR p_amount::TEXT IN ('NaN', 'Infinity', '-Infinity')
       OR p_amount <= 0 OR p_amount <> ROUND(p_amount, 2) OR p_amount > 999999.99
       OR v_currency <> 'USD' THEN
        RAISE EXCEPTION 'Invalid payout request';
    END IF;

    PERFORM 1 FROM public.profiles p
    WHERE p.id = p_actor_id AND (p.role = 'admin' OR
        (p.role = 'org_admin' AND p.organization_id = p_organization_id))
    FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unauthorized payout scope'; END IF;

    SELECT o.stripe_account_id INTO v_account
    FROM public.organizations o WHERE o.id = p_organization_id FOR SHARE;
    IF NULLIF(BTRIM(v_account), '') IS NULL THEN RAISE EXCEPTION 'Payout account unavailable'; END IF;

    SELECT w.* INTO v_wallet FROM public.organization_wallets w
    WHERE w.organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND OR UPPER(COALESCE(v_wallet.currency, '')) <> v_currency THEN
        RAISE EXCEPTION 'Organization wallet unavailable';
    END IF;

    SELECT l.* INTO v_existing FROM public.wallet_ledger l WHERE l.idempotency_key = v_key;
    IF FOUND THEN
        IF v_existing.wallet_id IS DISTINCT FROM v_wallet.id
           OR v_existing.amount IS DISTINCT FROM -p_amount
           OR v_existing.metadata->>'actor_id' IS DISTINCT FROM p_actor_id::TEXT
           OR v_existing.metadata->>'currency' IS DISTINCT FROM v_currency
           OR v_existing.metadata->>'stripe_account_id' IS DISTINCT FROM v_account THEN
            RAISE EXCEPTION 'Payout request identity conflict';
        END IF;
        RETURN jsonb_build_object(
            'success', true, 'ledger_id', v_existing.id, 'stripe_account_id', v_account,
            'payout_id', v_existing.external_reference, 'status', v_existing.metadata->>'status',
            -- Stripe idempotency keys can expire; never resubmit an ambiguous old request.
            'should_send', v_existing.transaction_type = 'payout_pending'
              AND v_existing.external_reference IS NULL
              AND v_existing.created_at > NOW() - INTERVAL '20 hours');
    END IF;

    IF COALESCE(v_wallet.balance, 0) < p_amount THEN RAISE EXCEPTION 'Insufficient wallet balance'; END IF;

    INSERT INTO public.wallet_ledger(wallet_id, amount, transaction_type, description, idempotency_key, metadata)
    VALUES(v_wallet.id, -p_amount, 'payout_pending', 'Payout pending',
        v_key, jsonb_build_object('source', 'organization-payout', 'status', 'pending',
            'actor_id', p_actor_id, 'organization_id', p_organization_id,
            'currency', v_currency, 'stripe_account_id', v_account))
    RETURNING * INTO v_existing;

    UPDATE public.organization_wallets
    SET balance = COALESCE(balance, 0) - p_amount, updated_at = NOW()
    WHERE id = v_wallet.id;

    RETURN jsonb_build_object('success', true, 'ledger_id', v_existing.id,
        'stripe_account_id', v_account, 'status', 'pending', 'should_send', true,
        'payout_id', NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Attach an actual provider payout and settle or reverse an existing reservation.
-- Only service-role callers may submit a provider response. Unknown outcomes stay reserved.
CREATE OR REPLACE FUNCTION public.apply_organization_payout_state(
    p_request_id UUID,
    p_payout_id TEXT,
    p_stripe_account_id TEXT,
    p_amount NUMERIC,
    p_currency TEXT,
    p_state TEXT
)
RETURNS JSONB AS $$
DECLARE
    v_key TEXT := 'ivisit:payout:request:' || p_request_id::TEXT;
    v_wallet_id UUID;
    v_reservation public.wallet_ledger%ROWTYPE;
    v_status TEXT;
BEGIN
    IF COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::JSONB->>'role', '') <> 'service_role' THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;
    IF p_request_id IS NULL OR NULLIF(BTRIM(p_payout_id), '') IS NULL
       OR NULLIF(BTRIM(p_stripe_account_id), '') IS NULL
       OR p_amount IS NULL OR p_amount <= 0
       OR p_state IS NULL OR p_state NOT IN ('pending', 'paid', 'failed', 'canceled') THEN
        RAISE EXCEPTION 'Invalid payout receipt';
    END IF;

    SELECT l.wallet_id INTO v_wallet_id FROM public.wallet_ledger l WHERE l.idempotency_key = v_key;
    IF NOT FOUND THEN RAISE EXCEPTION 'Payout reservation missing'; END IF;

    -- Consistent wallet-first lock ordering with the reservation and legacy paid webhook paths.
    PERFORM 1 FROM public.organization_wallets w WHERE w.id = v_wallet_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Payout wallet missing'; END IF;
    SELECT l.* INTO v_reservation FROM public.wallet_ledger l WHERE l.idempotency_key = v_key FOR UPDATE;
    IF NOT FOUND OR v_reservation.wallet_id IS DISTINCT FROM v_wallet_id
       OR v_reservation.amount IS DISTINCT FROM -p_amount
       OR v_reservation.metadata->>'source' IS DISTINCT FROM 'organization-payout'
       OR v_reservation.metadata->>'stripe_account_id' IS DISTINCT FROM p_stripe_account_id
       OR v_reservation.metadata->>'currency' IS DISTINCT FROM UPPER(COALESCE(p_currency, ''))
       OR (v_reservation.external_reference IS NOT NULL AND v_reservation.external_reference <> p_payout_id) THEN
        RAISE EXCEPTION 'Payout receipt identity mismatch';
    END IF;
    IF EXISTS (SELECT 1 FROM public.wallet_ledger l WHERE l.wallet_id = v_wallet_id
         AND l.external_reference = p_payout_id AND l.id <> v_reservation.id
         AND l.transaction_type IN ('payout', 'payout_pending', 'payout_failed', 'payout_canceled')) THEN
        RAISE EXCEPTION 'Payout receipt already belongs to another ledger entry';
    END IF;

    v_status := v_reservation.metadata->>'status';
    -- Failure/cancellation is final; stale pending/paid events cannot resurrect a reversed payout.
    IF v_status IN ('failed', 'canceled') OR (v_status = 'paid' AND p_state IN ('pending', 'paid')) THEN
        RETURN jsonb_build_object('success', true, 'already_processed', true,
            'ledger_id', v_reservation.id, 'status', v_status, 'payout_id', p_payout_id);
    END IF;
    IF v_status NOT IN ('pending', 'paid') OR v_status IS NULL THEN RAISE EXCEPTION 'Invalid existing payout state'; END IF;

    IF p_state IN ('failed', 'canceled') THEN
        INSERT INTO public.wallet_ledger(wallet_id, amount, transaction_type, description, reference_id, external_reference, idempotency_key, metadata)
        VALUES(v_wallet_id, p_amount, 'adjustment', 'Payout reservation released', v_reservation.id,
            p_payout_id, v_key || ':release', jsonb_build_object('source', 'organization-payout', 'status', p_state))
        ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING;
        IF NOT FOUND THEN RAISE EXCEPTION 'Payout release identity conflict'; END IF;
        UPDATE public.organization_wallets SET balance = COALESCE(balance, 0) + p_amount, updated_at = NOW()
        WHERE id = v_wallet_id;
    END IF;

    UPDATE public.wallet_ledger
    SET external_reference = p_payout_id,
        transaction_type = CASE WHEN p_state = 'paid' THEN 'payout' ELSE 'payout_' || p_state END,
        description = CASE WHEN p_state = 'paid' THEN 'Payout to bank' ELSE 'Payout ' || p_state END,
        metadata = metadata || jsonb_build_object('status', p_state)
    WHERE id = v_reservation.id;

    RETURN jsonb_build_object('success', true, 'already_processed', false,
        'ledger_id', v_reservation.id, 'wallet_id', v_wallet_id, 'status', p_state, 'payout_id', p_payout_id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.reserve_organization_payout(UUID, UUID, UUID, NUMERIC, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_organization_payout(UUID, UUID, UUID, NUMERIC, TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.apply_organization_payout_state(UUID, TEXT, TEXT, NUMERIC, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_organization_payout_state(UUID, TEXT, TEXT, NUMERIC, TEXT, TEXT) TO service_role;

-- Exact payout read for the original organization-scoped Console flow. Do not widen ledger RLS.
CREATE OR REPLACE FUNCTION public.get_organization_payout_receipt(
    p_organization_id UUID,
    p_request_id UUID
)
RETURNS JSONB AS $$
DECLARE
    v_actor UUID := auth.uid();
    v_receipt public.wallet_ledger%ROWTYPE;
BEGIN
    IF v_actor IS NULL OR p_organization_id IS NULL OR p_request_id IS NULL
       OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = v_actor
          AND (p.role = 'admin' OR (p.role = 'org_admin' AND p.organization_id = p_organization_id))) THEN
        RAISE EXCEPTION 'Unauthorized payout scope';
    END IF;
    SELECT l.* INTO v_receipt FROM public.wallet_ledger l
    JOIN public.organization_wallets w ON w.id = l.wallet_id
    WHERE w.organization_id = p_organization_id
      AND l.idempotency_key = 'ivisit:payout:request:' || p_request_id::TEXT
      AND l.metadata->>'source' = 'organization-payout';
    IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Payout receipt unavailable'); END IF;
    RETURN jsonb_build_object('success', true, 'request_id', p_request_id,
        'payout_id', v_receipt.external_reference, 'amount', -v_receipt.amount,
        'currency', v_receipt.metadata->>'currency', 'status', v_receipt.metadata->>'status',
        'created_at', v_receipt.created_at,
        'reconciliation_required', v_receipt.metadata->>'status' = 'pending' AND v_receipt.external_reference IS NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.get_organization_payout_receipt(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_organization_payout_receipt(UUID, UUID) TO authenticated;



CREATE OR REPLACE FUNCTION public.apply_stripe_payout_paid(
    p_payout_id TEXT,
    p_stripe_account_id TEXT,
    p_amount NUMERIC,
    p_provider_response JSONB DEFAULT '{}'::JSONB
)
RETURNS JSONB AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_payout_id TEXT := NULLIF(BTRIM(COALESCE(p_payout_id, '')), '');
    v_account_id TEXT := NULLIF(BTRIM(COALESCE(p_stripe_account_id, '')), '');
    v_amount NUMERIC := ROUND(COALESCE(p_amount, 0), 2);
    v_organization_id UUID;
    v_wallet_id UUID;
    v_ledger_id UUID;
    v_existing_amount NUMERIC;
    v_existing_wallet_id UUID;
    v_ledger_key TEXT;
BEGIN
    IF NOT v_is_service_role THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF v_payout_id IS NULL OR v_amount <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'Valid payout id and amount are required');
    END IF;


    -- A manual organization payout already reserved/debited its wallet. Finalize that same
    -- ledger claim instead of debiting again. Existing automatic/platform payouts use legacy settlement.
    IF p_provider_response #>> '{metadata,ivisit_payout_request_id}' IS NOT NULL THEN
        RETURN public.apply_organization_payout_state(
            (p_provider_response #>> '{metadata,ivisit_payout_request_id}')::UUID,
            v_payout_id, v_account_id, v_amount, p_provider_response->>'currency', 'paid');
    END IF;

    IF v_account_id IS NOT NULL THEN
        SELECT organization.id, wallet.id
        INTO v_organization_id, v_wallet_id
        FROM public.organizations organization
        JOIN public.organization_wallets wallet
          ON wallet.organization_id = organization.id
        WHERE organization.stripe_account_id = v_account_id
        ORDER BY organization.id
        LIMIT 1
        FOR UPDATE OF wallet;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'error', 'Stripe payout organization wallet not found');
        END IF;
    ELSE
        SELECT wallet.id
        INTO v_wallet_id
        FROM public.ivisit_main_wallet wallet
        ORDER BY wallet.id
        LIMIT 1
        FOR UPDATE;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'error', 'Platform payout wallet not found');
        END IF;
    END IF;

    -- Never debit a known reservation twice if a malformed provider receipt omits metadata.
    IF EXISTS (SELECT 1 FROM public.wallet_ledger l WHERE l.wallet_id = v_wallet_id
        AND l.external_reference = v_payout_id
        AND l.metadata->>'source' = 'organization-payout') THEN
        RAISE EXCEPTION 'Reserved payout receipt metadata missing';
    END IF;

    SELECT ledger.id, ledger.amount
    INTO v_ledger_id, v_existing_amount
    FROM public.wallet_ledger ledger
    WHERE ledger.wallet_id = v_wallet_id
      AND ledger.external_reference = v_payout_id
      AND ledger.transaction_type = 'payout'
    ORDER BY ledger.created_at
    LIMIT 1;

    IF FOUND THEN
        IF v_existing_amount IS DISTINCT FROM -v_amount THEN
            RETURN jsonb_build_object('success', false, 'error', 'Stripe payout receipt amount mismatch');
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'already_processed', true,
            'ledger_id', v_ledger_id,
            'wallet_id', v_wallet_id
        );
    END IF;

    v_ledger_key := 'stripe:payout:' || COALESCE(v_account_id, 'platform') || ':' || v_payout_id;

    INSERT INTO public.wallet_ledger (
        wallet_id,
        amount,
        transaction_type,
        description,
        external_reference,
        idempotency_key,
        metadata,
        created_at
    )
    VALUES (
        v_wallet_id,
        -v_amount,
        'payout',
        CASE
            WHEN v_account_id IS NULL THEN 'Platform Payout ' || v_payout_id || ' to bank'
            ELSE 'Payout ' || v_payout_id || ' to bank'
        END,
        v_payout_id,
        v_ledger_key,
        jsonb_build_object(
            'source', 'stripe-webhook',
            'stripe_account_id', v_account_id,
            'stripe_payout', COALESCE(p_provider_response, '{}'::JSONB)
        ),
        NOW()
    )
    ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING
    RETURNING id INTO v_ledger_id;

    IF v_ledger_id IS NULL THEN
        SELECT ledger.id, ledger.amount, ledger.wallet_id
        INTO v_ledger_id, v_existing_amount, v_existing_wallet_id
        FROM public.wallet_ledger ledger
        WHERE ledger.idempotency_key = v_ledger_key;

        IF NOT FOUND
           OR v_existing_amount IS DISTINCT FROM -v_amount
           OR v_existing_wallet_id IS DISTINCT FROM v_wallet_id THEN
            RETURN jsonb_build_object('success', false, 'error', 'Stripe payout idempotency conflict');
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'already_processed', true,
            'ledger_id', v_ledger_id,
            'wallet_id', v_wallet_id
        );
    END IF;

    IF v_account_id IS NOT NULL THEN
        UPDATE public.organization_wallets
        SET balance = COALESCE(balance, 0) - v_amount,
            updated_at = NOW()
        WHERE id = v_wallet_id;
    ELSE
        UPDATE public.ivisit_main_wallet
        SET balance = COALESCE(balance, 0) - v_amount,
            last_updated = NOW()
        WHERE id = v_wallet_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'already_processed', false,
        'organization_id', v_organization_id,
        'ledger_id', v_ledger_id,
        'wallet_id', v_wallet_id
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.apply_stripe_payout_paid(TEXT, TEXT, NUMERIC, JSONB) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.apply_stripe_payout_paid(TEXT, TEXT, NUMERIC, JSONB) TO service_role;
