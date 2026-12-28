DO $proof$
DECLARE aa uuid:='89c6dd91-65f1-4a8e-98fd-3ba4b771a162'; bb uuid:='68a5a0c7-41aa-4023-a0ca-0b5c34039612'; staff uuid:='7d868406-52f7-4456-a5e1-4c83c8d1c7a2'; org uuid:='550377fd-178a-4e01-9840-ac92f6391996'; other_org uuid:='2ce4b817-ce0f-4f6f-9a61-a08e863d2de0'; hosp uuid:='f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6'; foreign_hosp uuid:='2cedbf12-88a5-494a-9d1d-9c83683c0a69'; first jsonb; second jsonb; r jsonb;
BEGIN
PERFORM set_config('lock_timeout','2000ms',true);
PERFORM set_config('statement_timeout','25000ms',true);
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.provision_console_organization(p_payload JSONB)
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
        LIMIT 1;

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
$$;$ddl$;
INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
SELECT z,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',z::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false FROM unnest(ARRAY[aa,bb,staff]) z;
INSERT INTO public.organizations(id,name,organization_type,verification_status,is_active) VALUES(org,'Disposable evidence '||org,'hospital','verified',true),(other_org,'Disposable evidence '||other_org,'hospital','verified',true);
UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=org WHERE id=aa;
UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=other_org WHERE id=bb;
UPDATE public.profiles SET role='viewer',onboarding_status='complete',organization_id=org WHERE id=staff;
INSERT INTO public.hospitals(id,name,address,organization_id,provider_type,status,verified,verification_status,emergency_eligible,booking_eligible,dispatch_eligible) VALUES(hosp,'Evidence proof '||hosp,'Synthetic evidence proof',org,'hospital','available',true,'verified',false,false,false),(foreign_hosp,'Evidence proof '||foreign_hosp,'Synthetic evidence proof',other_org,'hospital','available',true,'verified',false,false,false);
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','89c6dd91-65f1-4a8e-98fd-3ba4b771a162')::text,true); PERFORM set_config('request.jwt.claim.sub','89c6dd91-65f1-4a8e-98fd-3ba4b771a162',true);
INSERT INTO storage.objects(bucket_id,name,metadata) VALUES('documents','onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf','{"mimetype":"application/pdf","size":1024}'),('documents','onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof2.pdf','{"mimetype":"application/pdf","size":1024}'),('documents','onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/bad.pdf','{"mimetype":"image/png","size":1024}');
first:=public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb);
IF NOT ((first->>'insertedCount')::int=1 AND first->'documents'->0->>'reviewStatus'='pending') THEN RAISE EXCEPTION 'missing evidence receipt'; END IF;
second:=public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb);
IF NOT ((second->>'insertedCount')::int=0 AND first->'documents'->0->>'documentId'=second->'documents'->0->>'documentId') THEN RAISE EXCEPTION 'retry changed identity'; END IF;
r:=public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":null,"documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof2.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb);
IF NOT ((r->>'insertedCount')::int=1 AND r->>'facilityId' IS NULL) THEN RAISE EXCEPTION 'organization-only evidence missing'; END IF;
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"2cedbf12-88a5-494a-9d1d-9c83683c0a69","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'EVIDENCE_FACILITY_UNAVAILABLE' THEN RAISE; END IF; END;
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"2ce4b817-ce0f-4f6f-9a61-a08e863d2de0","facilityId":"2cedbf12-88a5-494a-9d1d-9c83683c0a69","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'EVIDENCE_SCOPE_FORBIDDEN' THEN RAISE; END IF; END;
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/bad.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'DOCUMENT_FILE_INVALID' THEN RAISE; END IF; END;
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/missing.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'DOCUMENT_FILE_INVALID' THEN RAISE; END IF; END;
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":null,"documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'DOCUMENT_ALREADY_ASSIGNED' THEN RAISE; END IF; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','68a5a0c7-41aa-4023-a0ca-0b5c34039612')::text,true); PERFORM set_config('request.jwt.claim.sub','68a5a0c7-41aa-4023-a0ca-0b5c34039612',true);
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'EVIDENCE_SCOPE_FORBIDDEN' THEN RAISE; END IF; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','7d868406-52f7-4456-a5e1-4c83c8d1c7a2')::text,true); PERFORM set_config('request.jwt.claim.sub','7d868406-52f7-4456-a5e1-4c83c8d1c7a2',true);
BEGIN PERFORM public.provision_console_organization('{"action":"append_verification_evidence","organizationId":"550377fd-178a-4e01-9840-ac92f6391996","facilityId":"f6bc8245-8dfa-4a3b-abb4-f8b4ca9b7fe6","documents":[{"storagePath":"onboarding/89c6dd91-65f1-4a8e-98fd-3ba4b771a162/proof1.pdf","documentType":"license","originalName":"synthetic.pdf","mimeType":"application/pdf","sizeBytes":1024}]}'::jsonb); RAISE EXCEPTION 'unexpected evidence success'; EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'EVIDENCE_SCOPE_FORBIDDEN' THEN RAISE; END IF; END;
IF NOT ((SELECT count(*)=2 FROM public.organization_verification_documents WHERE organization_id=org)) THEN RAISE EXCEPTION 'unexpected evidence rows'; END IF;
IF NOT ((SELECT verification_status='verified' FROM public.organizations WHERE id=org) AND (SELECT verified AND verification_status='verified' FROM public.hospitals WHERE id=hosp)) THEN RAISE EXCEPTION 'verification status regressed'; END IF;
RAISE EXCEPTION 'IVISIT_EVIDENCE_HOSTED_ROLLBACK_PASS';
END $proof$;