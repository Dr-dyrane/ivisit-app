-- BEGIN AMBULANCE_RETIREMENT_FENCE
ALTER TABLE public.ambulances ADD COLUMN IF NOT EXISTS retired_at timestamptz;

-- Retirement has durable identity independent of reversible operational status.
CREATE OR REPLACE FUNCTION public.guard_ambulance_retirement()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_catalog AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    IF OLD.retired_at IS NOT NULL OR OLD.current_call IS NOT NULL
      OR OLD.status IN ('dispatched','on_trip','en_route','on_scene','returning')
      OR EXISTS (SELECT 1 FROM public.emergency_requests WHERE ambulance_id=OLD.id)
      OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE ambulance_id=OLD.id)
      OR EXISTS (SELECT 1 FROM public.ambulance_staff_assignments WHERE ambulance_id=OLD.id)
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
    IF OLD.current_call IS NOT NULL OR OLD.status NOT IN ('available','offline','maintenance','pending_approval')
      OR NEW.status <> 'offline' OR NEW.profile_id IS NOT NULL OR NEW.current_call IS NOT NULL
      OR NEW.telemetry_lease_expires_at IS NOT NULL
      OR EXISTS (SELECT 1 FROM public.emergency_requests WHERE ambulance_id=OLD.id AND status NOT IN ('completed','cancelled'))
      OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE ambulance_id=OLD.id AND status IN ('offered','accepted','arrived'))
      OR EXISTS (SELECT 1 FROM public.ambulance_staff_assignments WHERE ambulance_id=OLD.id AND status='active')
    THEN RAISE EXCEPTION 'AMBULANCE_RETIREMENT_BLOCKED' USING ERRCODE='23514'; END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_ambulance_retirement() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS zz_guard_ambulance_retirement ON public.ambulances;
CREATE TRIGGER zz_guard_ambulance_retirement BEFORE INSERT OR UPDATE OR DELETE ON public.ambulances
FOR EACH ROW EXECUTE FUNCTION public.guard_ambulance_retirement();

-- Serialize association creation with retirement's row lock. Existing terminal
-- history can still be read/annotated; a retired unit cannot be newly linked or
-- reactivated by an old client, service workflow, or stale retry.
CREATE OR REPLACE FUNCTION public.guard_retired_ambulance_reference()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_catalog AS $$
DECLARE v_retired timestamptz; v_check boolean := true;
BEGIN
  IF NEW.ambulance_id IS NULL THEN RETURN NEW; END IF;
  IF TG_OP='UPDATE' AND NEW.ambulance_id IS NOT DISTINCT FROM OLD.ambulance_id THEN
    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;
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
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_retired_ambulance_reference() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_request ON public.emergency_requests;
CREATE TRIGGER zz_guard_retired_ambulance_request BEFORE INSERT OR UPDATE OF ambulance_id,status
ON public.emergency_requests FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_reference();
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_offer ON public.emergency_responder_assignments;
CREATE TRIGGER zz_guard_retired_ambulance_offer BEFORE INSERT OR UPDATE OF ambulance_id,status
ON public.emergency_responder_assignments FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_reference();
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_staff ON public.ambulance_staff_assignments;
CREATE TRIGGER zz_guard_retired_ambulance_staff BEFORE INSERT OR UPDATE OF ambulance_id,status
ON public.ambulance_staff_assignments FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_reference();

-- Old profile cache is not dispatch authority, but cannot advertise a retired unit.
CREATE OR REPLACE FUNCTION public.guard_retired_ambulance_profile_link()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_catalog AS $$
DECLARE v_unit record;
BEGIN
  IF NEW.assigned_ambulance_id IS NULL THEN RETURN NEW; END IF;
  IF TG_OP='UPDATE' AND NEW.assigned_ambulance_id IS NOT DISTINCT FROM OLD.assigned_ambulance_id THEN RETURN NEW; END IF;
  FOR v_unit IN SELECT retired_at FROM public.ambulances
    WHERE id::text=NEW.assigned_ambulance_id OR display_id=NEW.assigned_ambulance_id ORDER BY id FOR SHARE
  LOOP
    IF v_unit.retired_at IS NOT NULL THEN RAISE EXCEPTION 'AMBULANCE_RETIRED' USING ERRCODE='42501'; END IF;
  END LOOP;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_retired_ambulance_profile_link() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS zz_guard_retired_ambulance_profile_link ON public.profiles;
CREATE TRIGGER zz_guard_retired_ambulance_profile_link BEFORE INSERT OR UPDATE OF assigned_ambulance_id
ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.guard_retired_ambulance_profile_link();
-- END AMBULANCE_RETIREMENT_FENCE
