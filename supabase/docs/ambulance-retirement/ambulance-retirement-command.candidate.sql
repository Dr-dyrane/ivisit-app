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
