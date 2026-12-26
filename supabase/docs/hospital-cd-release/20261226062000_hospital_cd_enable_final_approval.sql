-- ROOT-ONLY PHASE 2: execute only AFTER exact deployed Edge discovery suppression + auth/Storage proof.
-- Never run as part of phase 1 db push. Use exact app-owned project reference.
DO $rollout$ BEGIN
 IF current_user IS DISTINCT FROM 'postgres'
 OR to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NULL
 OR to_regprocedure('public.retired_provider_discovery_ordinals(jsonb)') IS NULL
 OR has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR NOT has_function_privilege('service_role','public.retired_provider_discovery_ordinals(jsonb)','EXECUTE')
 OR EXISTS(SELECT 1 FROM public.hospitals WHERE retired_at IS NOT NULL)
 THEN RAISE EXCEPTION 'HOSPITAL_CD_PHASE2_CATALOG_NOT_READY'; END IF;
END $rollout$;
GRANT EXECUTE ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) TO authenticated;
DO $rollout$ BEGIN
 IF NOT has_function_privilege('authenticated','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR has_function_privilege('anon','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 OR has_function_privilege('service_role','public.approve_hospital_retirement_review(uuid,uuid,text)','EXECUTE')
 THEN RAISE EXCEPTION 'HOSPITAL_CD_PHASE2_PERMISSIONS'; END IF;
END $rollout$;
