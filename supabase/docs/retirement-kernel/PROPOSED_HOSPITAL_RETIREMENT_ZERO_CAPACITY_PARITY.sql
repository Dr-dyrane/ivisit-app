-- Follow-up: canonical source org_structure normalize_hospital_bed_state
-- always materializes four zero keys for a new unused hospital. Do not
-- manufacture emptiness by resetting inventory: recognize exact existing zero
-- representation in the blocker. Apply after indirect fence, before discovery.
BEGIN;
DO $$ BEGIN
 IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes'
 THEN RAISE EXCEPTION 'Disposable fixture required'; END IF;
END $$;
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
COMMIT;
