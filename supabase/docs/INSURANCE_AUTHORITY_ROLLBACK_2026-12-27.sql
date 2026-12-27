DO $proof$ DECLARE a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid(); result jsonb; BEGIN
EXECUTE $stmt0$CREATE OR REPLACE FUNCTION public.validate_insurance_coverage(p_user_id uuid, p_hospital_id uuid, p_estimated_cost numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO public, pg_temp
AS $function$
DECLARE
    v_active_policy BOOLEAN;
    v_coverage_amount NUMERIC;
    v_policy_type TEXT;
    v_result JSONB;
BEGIN

    -- Only the patient or trusted service may inspect this patient's coverage.
    IF COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role' IS DISTINCT FROM 'service_role'
       AND (auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM p_user_id) THEN
        RAISE EXCEPTION 'INSURANCE_POLICY_ACCESS_DENIED' USING ERRCODE = '42501';
    END IF;
    -- Get user's active insurance policy
    SELECT 
        is_active,
        coverage_amount,
        policy_type
    INTO v_active_policy, v_coverage_amount, v_policy_type
    FROM public.insurance_policies 
    WHERE user_id = p_user_id 
    AND is_active = true
    ORDER BY is_default DESC, created_at DESC
    LIMIT 1;
    
    IF NOT COALESCE(v_active_policy, false) THEN
        RETURN jsonb_build_object(
            'covered', false,
            'error', 'No active insurance policy found',
            'code', 'NO_ACTIVE_POLICY'
        );
    END IF;
    
    -- Check coverage amount
    IF v_coverage_amount < p_estimated_cost THEN
        RETURN jsonb_build_object(
            'covered', false,
            'error', 'Estimated cost exceeds coverage amount',
            'coverage_amount', v_coverage_amount,
            'estimated_cost', p_estimated_cost,
            'code', 'INSUFFICIENT_COVERAGE'
        );
    END IF;
    
    v_result := jsonb_build_object(
        'covered', true,
        'policy_type', v_policy_type,
        'coverage_amount', v_coverage_amount,
        'estimated_cost', p_estimated_cost,
        'remaining_coverage', v_coverage_amount - p_estimated_cost,
        'validated_at', NOW()
    );
    
    RETURN v_result;
END;
$function$;$stmt0$;REVOKE ALL ON FUNCTION public.validate_insurance_coverage(UUID, UUID, NUMERIC) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.validate_insurance_coverage(UUID, UUID, NUMERIC) TO authenticated, service_role;
EXECUTE $stmt1$CREATE OR REPLACE FUNCTION public.get_insurance_policies(p_user_id uuid, p_include_inactive boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO public, pg_temp
AS $function$
DECLARE
    v_policies JSONB;
    v_result JSONB;
BEGIN

    -- Only the patient or trusted service may inspect this patient's coverage.
    IF COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role' IS DISTINCT FROM 'service_role'
       AND (auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM p_user_id) THEN
        RAISE EXCEPTION 'INSURANCE_POLICY_ACCESS_DENIED' USING ERRCODE = '42501';
    END IF;
    -- Get user's insurance policies
    SELECT jsonb_agg(
        jsonb_build_object(
            'id', id,
            'provider', provider,
            'policy_number', policy_number,
            'policy_type', policy_type,
            'coverage_amount', coverage_amount,
            'is_active', is_active,
            'is_default', is_default,
            'created_at', created_at,
            'updated_at', updated_at
        ) ORDER BY is_default DESC NULLS LAST, created_at DESC
    ) INTO v_policies
    FROM public.insurance_policies 
    WHERE user_id = p_user_id 
    AND (p_include_inactive OR is_active = true);
    
    v_result := jsonb_build_object(
        'success', true,
        'policies', COALESCE(v_policies, '[]'::jsonb),
        'user_id', p_user_id,
        'retrieved_at', NOW()
    );
    
    RETURN v_result;
END;
$function$;$stmt1$;REVOKE ALL ON FUNCTION public.get_insurance_policies(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_insurance_policies(UUID, BOOLEAN) TO authenticated, service_role;
IF has_function_privilege('anon','public.get_insurance_policies(uuid,boolean)','EXECUTE') OR has_function_privilege('anon','public.validate_insurance_coverage(uuid,uuid,numeric)','EXECUTE') THEN RAISE EXCEPTION 'anon acl'; END IF;
IF NOT has_function_privilege('authenticated','public.get_insurance_policies(uuid,boolean)','EXECUTE') OR NOT has_function_privilege('service_role','public.validate_insurance_coverage(uuid,uuid,numeric)','EXECUTE') THEN RAISE EXCEPTION 'required acl'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub',a)::text,true);
PERFORM set_config('request.jwt.claim.sub',a::text,true);
BEGIN PERFORM public.get_insurance_policies(b,false); RAISE EXCEPTION 'foreign read succeeded'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN PERFORM public.validate_insurance_coverage(b,b,100); RAISE EXCEPTION 'foreign validation succeeded'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
result:=public.get_insurance_policies(a,false);
IF result->'policies' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'own empty list'; END IF;
result:=public.validate_insurance_coverage(a,b,100);
IF result->>'code' IS DISTINCT FROM 'NO_ACTIVE_POLICY' THEN RAISE EXCEPTION 'own empty coverage'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','service_role')::text,true);
result:=public.get_insurance_policies(b,false);
IF result->'policies' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'service read'; END IF;
RAISE EXCEPTION 'INSURANCE_AUTHORITY_ROLLBACK_OK'; END $proof$;