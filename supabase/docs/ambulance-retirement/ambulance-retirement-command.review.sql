-- BEGIN AMBULANCE_RETIREMENT_COMMAND
CREATE OR REPLACE FUNCTION public.retire_ambulance(p_ambulance_id uuid, p_expected_updated_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_catalog AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_actor_org uuid; v_unit public.ambulances%ROWTYPE;
  v_station_org uuid; v_org uuid; v_at timestamptz; v_drivers uuid[]; v_driver uuid; v_staff_count int;
BEGIN
  IF v_actor IS NULL OR p_ambulance_id IS NULL OR p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION 'AMBULANCE_RETIREMENT_AUTH_REQUIRED' USING ERRCODE='42501';
  END IF;
  SELECT role,organization_id INTO v_role,v_actor_org FROM public.profiles WHERE id=v_actor FOR SHARE;
  IF v_role IS NULL OR v_role NOT IN ('admin','org_admin') THEN RAISE EXCEPTION 'Unauthorized' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_unit FROM public.ambulances WHERE id=p_ambulance_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ambulance not found' USING ERRCODE='P0002'; END IF;
  IF v_unit.hospital_id IS NOT NULL THEN
    SELECT organization_id INTO v_station_org FROM public.hospitals WHERE id=v_unit.hospital_id FOR SHARE;
    IF NOT FOUND OR (v_unit.organization_id IS NOT NULL AND v_unit.organization_id IS DISTINCT FROM v_station_org) THEN
      RAISE EXCEPTION 'AMBULANCE_OWNERSHIP_CONFLICT' USING ERRCODE='42501';
    END IF;
  END IF;
  v_org := COALESCE(v_unit.organization_id,v_station_org);
  IF v_org IS NULL OR (v_role='org_admin' AND v_actor_org IS DISTINCT FROM v_org) THEN
    RAISE EXCEPTION 'Unauthorized: ambulance outside actor organization' USING ERRCODE='42501';
  END IF;
  IF v_unit.retired_at IS NOT NULL THEN
    RETURN jsonb_build_object('success',true,'already_retired',true,'ambulance_id',v_unit.id,'retired_at',v_unit.retired_at,'status',v_unit.status,'updated_at',v_unit.updated_at);
  END IF;
  IF v_unit.updated_at IS DISTINCT FROM p_expected_updated_at THEN RAISE EXCEPTION 'AMBULANCE_CHANGED_REVIEW_AGAIN' USING ERRCODE='40001'; END IF;
  IF v_unit.current_call IS NOT NULL OR v_unit.status NOT IN ('available','offline','maintenance','pending_approval')
    OR EXISTS (SELECT 1 FROM public.emergency_requests WHERE ambulance_id=v_unit.id AND status NOT IN ('completed','cancelled'))
    OR EXISTS (SELECT 1 FROM public.emergency_responder_assignments WHERE ambulance_id=v_unit.id AND status IN ('offered','accepted','arrived'))
  THEN RAISE EXCEPTION 'AMBULANCE_RETIREMENT_BLOCKED' USING ERRCODE='23514'; END IF;
  -- Capture authoritative linked drivers before releasing existing assignments.
  SELECT array_agg(DISTINCT driver) INTO v_drivers FROM (
    SELECT v_unit.profile_id AS driver WHERE v_unit.profile_id IS NOT NULL
    UNION ALL SELECT responder_id FROM public.ambulance_staff_assignments WHERE ambulance_id=v_unit.id AND status='active'
    UNION ALL SELECT id FROM public.profiles WHERE assigned_ambulance_id=v_unit.id::text OR assigned_ambulance_id=v_unit.display_id
  ) d;
  v_at := clock_timestamp();
  UPDATE public.ambulance_staff_assignments SET
    status=CASE WHEN starts_at>=v_at THEN 'cancelled' ELSE 'ended' END,
    ends_at=CASE WHEN starts_at>=v_at THEN ends_at ELSE v_at END,
    ended_by=v_actor,end_reason='ambulance_retired',updated_at=v_at
  WHERE ambulance_id=v_unit.id AND status='active';
  GET DIAGNOSTICS v_staff_count=ROW_COUNT;
  UPDATE public.profiles SET assigned_ambulance_id=NULL
    WHERE assigned_ambulance_id=v_unit.id::text OR assigned_ambulance_id=v_unit.display_id;
  UPDATE public.ambulances SET retired_at=v_at,status='offline',profile_id=NULL,
    current_call=NULL,eta=NULL,telemetry_lease_expires_at=NULL,updated_at=v_at
  WHERE id=v_unit.id RETURNING * INTO v_unit;
  INSERT INTO public.admin_audit_log(admin_id,action,details)
    VALUES(v_actor,'ambulance_retired',jsonb_build_object('ambulance_id',v_unit.id,'organization_id',v_org,'station_id',v_unit.hospital_id,'retired_at',v_at,'released_driver_ids',COALESCE(to_jsonb(v_drivers),'[]'::jsonb),'ended_staffing_count',v_staff_count));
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
