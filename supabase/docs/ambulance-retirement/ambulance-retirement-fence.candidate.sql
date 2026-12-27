-- BEGIN AMBULANCE_RETIREMENT_FENCE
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
