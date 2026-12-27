DO $proof$ DECLARE a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid(); adm uuid; BEGIN
EXECUTE $stmt1$CREATE OR REPLACE FUNCTION public.update_profile_by_admin(target_user_id UUID, profile_data JSONB)
RETURNS JSONB AS $$
DECLARE
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_target public.profiles%ROWTYPE;
    v_requested_role TEXT;
    v_requested_org_id UUID;
    v_requested_provider_type TEXT;
BEGIN
    SELECT role, organization_id INTO v_actor_role, v_actor_org_id
    FROM public.profiles
    WHERE id = auth.uid();

    IF auth.uid() IS NULL OR COALESCE(v_actor_role, '') NOT IN ('admin', 'org_admin') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    SELECT * INTO v_target
    FROM public.profiles
    WHERE id = target_user_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Profile not found';
    END IF;

    IF profile_data ? 'email' THEN
        RAISE EXCEPTION 'Email changes require the Auth account receiver';
    END IF;

    v_requested_role := NULLIF(BTRIM(profile_data->>'role'), '');
    v_requested_org_id := CASE
        WHEN profile_data ? 'organization_id' AND NULLIF(profile_data->>'organization_id', '') IS NOT NULL
            THEN (profile_data->>'organization_id')::UUID
        WHEN profile_data ? 'organization_id' THEN NULL
        ELSE v_target.organization_id
    END;

    v_requested_provider_type := CASE
        WHEN (profile_data->>'provider_type') = '' THEN NULL
        WHEN (profile_data->>'provider_type') IS NOT NULL THEN profile_data->>'provider_type'
        ELSE v_target.provider_type
    END;

    IF v_requested_org_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = v_requested_org_id) THEN
        RAISE EXCEPTION 'Organization scope is invalid';
    END IF;

    IF v_actor_role = 'org_admin' THEN
        IF v_actor_org_id IS NULL OR v_target.organization_id IS DISTINCT FROM v_actor_org_id THEN
            RAISE EXCEPTION 'Organization scope does not match';
        END IF;

        IF profile_data ? 'bvn_verified'
           OR (profile_data ? 'organization_id' AND v_requested_org_id IS DISTINCT FROM v_actor_org_id)
           OR (v_requested_role IS NOT NULL AND v_requested_role NOT IN ('provider', 'viewer', 'dispatcher')) THEN
            RAISE EXCEPTION 'Platform admin approval is required';
        END IF;

        IF v_target.role IN ('admin', 'org_admin', 'sponsor') THEN
            RAISE EXCEPTION 'Platform admin approval is required';
        END IF;
    END IF;

    -- Doctor linkage owns historical visits and live care responsibilities.
    -- Generic account editing cannot transfer or revoke this identity without
    -- an explicitly approved continuity workflow. No effect on nonlinked
    -- accounts, unchanged identity fields, or ordinary profile/BVN edits.
    IF (
        COALESCE(v_requested_role, v_target.role) IS DISTINCT FROM v_target.role
        OR v_requested_provider_type IS DISTINCT FROM v_target.provider_type
        OR v_requested_org_id IS DISTINCT FROM v_target.organization_id
    ) AND EXISTS (SELECT 1 FROM public.doctors d WHERE d.profile_id = v_target.id) THEN
        RAISE EXCEPTION 'DOCTOR_IDENTITY_CONTINUITY_REQUIRED' USING ERRCODE = '42501';
    END IF;

    UPDATE public.profiles
    SET
        full_name = COALESCE(profile_data->>'full_name', full_name),
        username = CASE
            WHEN (profile_data->>'username') = '' THEN NULL
            WHEN (profile_data->>'username') IS NOT NULL THEN profile_data->>'username'
            ELSE username
        END,
        phone = COALESCE(profile_data->>'phone', phone),
        role = COALESCE(v_requested_role, role),
        organization_id = CASE
            WHEN profile_data ? 'organization_id' THEN v_requested_org_id
            ELSE organization_id
        END,
        provider_type = CASE
            WHEN (profile_data->>'provider_type') = '' THEN NULL
            WHEN (profile_data->>'provider_type') IS NOT NULL THEN profile_data->>'provider_type'
            ELSE provider_type
        END,
        bvn_verified = COALESCE((profile_data->>'bvn_verified')::BOOLEAN, bvn_verified),
        address = CASE
            WHEN (profile_data->>'address') = '' THEN NULL
            WHEN (profile_data->>'address') IS NOT NULL THEN profile_data->>'address'
            ELSE address
        END,
        gender = CASE
            WHEN (profile_data->>'gender') = '' THEN NULL
            WHEN (profile_data->>'gender') IS NOT NULL THEN profile_data->>'gender'
            ELSE gender
        END,
        date_of_birth = CASE
            WHEN (profile_data->>'date_of_birth') = '' THEN NULL
            WHEN (profile_data->>'date_of_birth') IS NOT NULL THEN profile_data->>'date_of_birth'
            ELSE date_of_birth
        END,
        updated_at = NOW()
    WHERE id = target_user_id;

    RETURN jsonb_build_object(
        'success', true,
        'id', target_user_id,
        'role', COALESCE(v_requested_role, v_target.role),
        'organizationId', v_requested_org_id
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public;$stmt1$;
EXECUTE $stmt2$CREATE OR REPLACE FUNCTION public.sync_doctor_record_from_profile()
RETURNS TRIGGER AS $$
DECLARE
    v_name TEXT;
    v_hospital_id UUID;
    v_candidate_facility_ids UUID[];
    v_existing_doctor BOOLEAN;
BEGIN
    IF NEW.role = 'provider' AND NEW.provider_type = 'doctor' THEN
        v_name := NULLIF(BTRIM(COALESCE(NEW.full_name, '')), '');
        IF v_name IS NULL THEN
            v_name := NULLIF(BTRIM(CONCAT_WS(' ', NULLIF(NEW.first_name, ''), NULLIF(NEW.last_name, ''))), '');
        END IF;
        IF v_name IS NULL THEN
            v_name := COALESCE(NULLIF(SPLIT_PART(COALESCE(NEW.email, ''), '@', 1), ''), 'Doctor');
        END IF;

        -- Preserve an existing explicit association, including an unassigned row.
        -- Ordinary profile edits must not infer a different facility.
        SELECT d.hospital_id INTO v_hospital_id
        FROM public.doctors d
        WHERE d.profile_id = NEW.id;
        v_existing_doctor := FOUND;

        IF NOT v_existing_doctor AND NEW.organization_id IS NOT NULL THEN
            -- Only infer a sole verified, operational clinical facility in the
            -- approved organization. No arbitrary oldest-facility selection.
            -- The lifecycle columns are installed in 0100 on fresh bootstrap;
            -- row JSON lookup keeps the earlier 0009 donor order compatible.
            SELECT array_agg(h.id ORDER BY h.id) INTO v_candidate_facility_ids
            FROM public.hospitals h
            JOIN public.organizations o ON o.id = h.organization_id
            WHERE h.organization_id = NEW.organization_id
              AND o.is_active IS TRUE
              AND o.verification_status = 'verified'
              AND h.verified IS TRUE
              AND h.verification_status IN ('verified', 'partner')
              AND h.provider_type IN ('hospital', 'clinic')
              AND h.status IN ('available', 'busy', 'full')
              AND to_jsonb(h)->>'retired_at' IS NULL
              AND COALESCE((to_jsonb(h)->>'management_activation_pending')::boolean, false) IS FALSE;

            IF cardinality(v_candidate_facility_ids) = 1 THEN
                v_hospital_id := v_candidate_facility_ids[1];
            END IF;
        END IF;

        -- Mark identity changes as profile-owned so the doctors-table guard can
        -- distinguish this canonical sync from direct Console edits.
        PERFORM set_config('ivisit.allow_doctor_profile_sync', '1', true);

        INSERT INTO public.doctors (
            profile_id,
            hospital_id,
            name,
            specialization,
            email,
            phone,
            status,
            is_available
        )
        VALUES (
            NEW.id,
            v_hospital_id,
            v_name,
            'General Medicine',
            NEW.email,
            NEW.phone,
            'invited',
            false
        )
        ON CONFLICT (profile_id) DO UPDATE
        SET
            name = EXCLUDED.name,
            email = EXCLUDED.email,
            phone = EXCLUDED.phone,
            hospital_id = COALESCE(doctors.hospital_id, EXCLUDED.hospital_id),
            updated_at = NOW();
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;$stmt2$;
IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.profiles'::regclass AND tgname='on_profile_sync_doctor_record' AND tgenabled='O') THEN RAISE EXCEPTION 'missing sync trigger'; END IF;
IF EXISTS(SELECT 1 FROM (VALUES ('organization_id'),('verified'),('verification_status'),('provider_type'),('status')) AS wanted(c) WHERE NOT EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='hospitals' AND column_name=wanted.c)) THEN RAISE EXCEPTION 'hospital contract mismatch'; END IF;
IF has_function_privilege('anon','public.update_profile_by_admin(uuid,jsonb)','EXECUTE') OR NOT has_function_privilege('authenticated','public.update_profile_by_admin(uuid,jsonb)','EXECUTE') THEN RAISE EXCEPTION 'profile rpc grants changed'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub',a)::text,true);
PERFORM set_config('request.jwt.claim.sub',a::text,true);
BEGIN
 PERFORM public.update_profile_by_admin(b,'{}'::jsonb);
 RAISE EXCEPTION 'missing profile access accepted';
EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'Unauthorized' THEN RAISE; END IF; END;
SELECT id INTO adm FROM public.profiles WHERE role='admin' LIMIT 1;
IF adm IS NULL THEN RAISE EXCEPTION 'missing admin fixture'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub',adm)::text,true);
PERFORM set_config('request.jwt.claim.sub',adm::text,true);
BEGIN
 PERFORM public.update_profile_by_admin(b,'{}'::jsonb);
 RAISE EXCEPTION 'missing target accepted';
EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'Profile not found' THEN RAISE; END IF; END;
RAISE EXCEPTION 'STAFF_LINKED_ROLLBACK_OK'; END $proof$;