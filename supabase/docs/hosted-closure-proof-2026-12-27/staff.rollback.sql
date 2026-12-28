DO $proof$
DECLARE aa uuid:='1d47d755-2251-42c2-83d3-704666d66e91'; bb uuid:='044c69ed-7bf0-4d07-b5f5-13bcc9b635b1'; xx uuid:='953c3d5f-8820-4a24-b8f4-557d4c5d9d81'; staff uuid:='ddfaf0a2-3cc0-4812-bb40-07fcdc07b087'; patient uuid:='c4b9ee73-e468-4233-914d-a12426cdf595'; hosp uuid:='452237d1-01a7-4d70-b029-7d12dcf93119'; own_visit uuid:='99ff1f01-e99f-4c88-bb4a-031ed91f5c4b'; work_visit uuid:='b207164a-e44d-4a1c-9fb1-5fcc6f72f694'; o uuid:='8e27f36e-ce1e-4226-b0ad-82120a74d415'; oo uuid:='16c0ec26-d82a-4686-87e4-eb0afdb60bd2'; d uuid; revision timestamptz; result jsonb;
BEGIN
PERFORM set_config('lock_timeout','2000ms',true);
PERFORM set_config('statement_timeout','25000ms',true);
ALTER TABLE public.profiles ADD COLUMN staff_departed_at timestamptz;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.p_is_departed_staff()
RETURNS BOOLEAN LANGUAGE SQL STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND staff_departed_at IS NOT NULL);
$$;$ddl$;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.p_is_emergency_chat_participant(p_room_id UUID)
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
$$;$ddl$;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.p_is_async_consult_participant(p_room_id UUID)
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
$$;$ddl$;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.p_can_read_visit(p_visit_id UUID)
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
$$;$ddl$;
REVOKE ALL ON FUNCTION public.p_is_departed_staff() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.p_is_departed_staff() TO authenticated,service_role;
-- BEGIN SCOPED STAFF DEPARTURE (source-only candidate)
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.depart_organization_staff(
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
$$;$ddl$;
REVOKE ALL ON FUNCTION public.depart_organization_staff(UUID, UUID, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.depart_organization_staff(UUID, UUID, TIMESTAMPTZ) TO authenticated;

-- A departed identity may still edit ordinary personal account fields.
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.guard_departed_staff_profile()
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
$$;$ddl$;
DROP TRIGGER IF EXISTS guard_departed_staff_profile ON public.profiles;
CREATE TRIGGER guard_departed_staff_profile BEFORE UPDATE OR DELETE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_staff_profile();

EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.guard_departed_doctor()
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
$$;$ddl$;
DROP TRIGGER IF EXISTS guard_departed_doctor ON public.doctors;
CREATE TRIGGER guard_departed_doctor BEFORE INSERT OR UPDATE OR DELETE ON public.doctors
FOR EACH ROW EXECUTE FUNCTION public.guard_departed_doctor();

-- Active assignment writers serialize with departure through existing identity
-- rows. Terminal history remains writable by its original authorized lifecycle.
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.guard_departed_staff_assignment()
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
$$;$ddl$;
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


INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
SELECT z,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',z::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false FROM unnest(ARRAY[aa,bb,xx,staff,patient]) z;
INSERT INTO public.organizations(id,name,organization_type,verification_status,is_active) VALUES(o,'Disposable staff proof '||o,'hospital','verified',true),(oo,'Disposable foreign proof '||oo,'hospital','verified',true);
UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=o WHERE id=aa;
UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=oo WHERE id=bb;
UPDATE public.profiles SET role='admin' WHERE id=xx;
INSERT INTO public.hospitals(id,name,address,organization_id,provider_type,status,verified,verification_status,emergency_eligible,booking_eligible,dispatch_eligible) VALUES(hosp,'Synthetic staff proof '||hosp,'Synthetic staff proof',o,'hospital','available',true,'verified',false,false,false);
UPDATE public.profiles SET role='provider',provider_type='doctor',organization_id=o,full_name='Synthetic doctor' WHERE id=staff;
SELECT id INTO d FROM public.doctors WHERE profile_id=staff;
IF NOT (d IS NOT NULL) THEN RAISE EXCEPTION 'doctor sync missing'; END IF;
INSERT INTO public.visits(id,user_id,doctor_id,hospital_id,status,care_mode,scheduled_start_at,scheduled_end_at,scheduled_timezone,booking_idempotency_key) VALUES(own_visit,staff,NULL,hosp,'completed','in_person',now()-interval '2 hours',now()-interval '1 hour','UTC',gen_random_uuid()),(work_visit,patient,d,hosp,'upcoming','in_person',now()+interval '1 day',now()+interval '25 hours','UTC',gen_random_uuid());
SELECT updated_at INTO revision FROM public.profiles WHERE id=staff;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','044c69ed-7bf0-4d07-b5f5-13bcc9b635b1')::text,true); PERFORM set_config('request.jwt.claim.sub','044c69ed-7bf0-4d07-b5f5-13bcc9b635b1',true);
BEGIN PERFORM public.depart_organization_staff(staff,o,revision); RAISE EXCEPTION 'foreign allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','ddfaf0a2-3cc0-4812-bb40-07fcdc07b087')::text,true); PERFORM set_config('request.jwt.claim.sub','ddfaf0a2-3cc0-4812-bb40-07fcdc07b087',true);
BEGIN PERFORM public.depart_organization_staff(staff,o,revision); RAISE EXCEPTION 'self allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
IF NOT (public.p_can_read_visit(work_visit)) THEN RAISE EXCEPTION 'initial clinician scope missing'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','1d47d755-2251-42c2-83d3-704666d66e91')::text,true); PERFORM set_config('request.jwt.claim.sub','1d47d755-2251-42c2-83d3-704666d66e91',true);
BEGIN PERFORM public.depart_organization_staff(staff,o,revision); RAISE EXCEPTION 'active obligation allowed'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STAFF_DEPARTURE_RESOLVE_ACTIVE_OBLIGATIONS' THEN RAISE; END IF; END;
UPDATE public.visits SET status='completed' WHERE id=work_visit;
BEGIN PERFORM public.depart_organization_staff(staff,o,'2000-01-01'::timestamptz); RAISE EXCEPTION 'stale revision allowed'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STAFF_DEPARTURE_REFRESH_REQUIRED' THEN RAISE; END IF; END;
result:=public.depart_organization_staff(staff,o,revision);
IF NOT ((result->>'success')::boolean AND result->>'profile_id'=staff::text) THEN RAISE EXCEPTION 'invalid departure receipt'; END IF;
IF NOT ((SELECT role='patient' AND organization_id IS NULL AND staff_departed_at IS NOT NULL FROM public.profiles WHERE id=staff)) THEN RAISE EXCEPTION 'profile not detached'; END IF;
IF NOT ((SELECT status='off_duty' AND profile_id=staff AND NOT is_available FROM public.doctors WHERE id=d)) THEN RAISE EXCEPTION 'doctor identity or off duty failed'; END IF;
IF NOT ((SELECT count(*)=1 FROM auth.users WHERE id=staff)) THEN RAISE EXCEPTION 'auth erased'; END IF;
IF NOT ((SELECT count(*)=2 FROM public.visits WHERE id IN (own_visit,work_visit))) THEN RAISE EXCEPTION 'history erased'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','ddfaf0a2-3cc0-4812-bb40-07fcdc07b087')::text,true); PERFORM set_config('request.jwt.claim.sub','ddfaf0a2-3cc0-4812-bb40-07fcdc07b087',true);
IF NOT (public.p_can_read_visit(own_visit) AND NOT public.p_can_read_visit(work_visit)) THEN RAISE EXCEPTION 'former professional scope retained or personal lost'; END IF;
BEGIN UPDATE public.doctors SET is_available=true WHERE id=d; RAISE EXCEPTION 'reactivation allowed'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STAFF_DEPARTED' THEN RAISE; END IF; END;
BEGIN UPDATE public.visits SET status='upcoming' WHERE id=work_visit; RAISE EXCEPTION 'new work allowed'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STAFF_DEPARTED' THEN RAISE; END IF; END;
BEGIN UPDATE public.profiles SET role='provider',organization_id=o WHERE id=staff; RAISE EXCEPTION 'rehire allowed'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STAFF_REHIRE_REQUIRES_APPROVED_CONTINUITY_WORKFLOW' THEN RAISE; END IF; END;
BEGIN DELETE FROM public.profiles WHERE id=staff; RAISE EXCEPTION 'delete allowed'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STAFF_HISTORY_PRESERVATION_REQUIRED' THEN RAISE; END IF; END;
RAISE EXCEPTION 'IVISIT_STAFF_HOSTED_ROLLBACK_PASS';
END $proof$;