-- 🛰️ Module 08: Emergency Logic (Fluid Edition)
-- Atomic operations for emergency lifecycles

-- Bed category accounting and payment reservation helpers
CREATE OR REPLACE FUNCTION public.normalize_bed_category_key(v text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
 SELECT CASE lower(btrim(coalesce(v,'')))
 WHEN 'general' THEN 'standard' WHEN 'ward' THEN 'standard' WHEN 'shared' THEN 'standard' WHEN 'standard_bed' THEN 'standard'
 WHEN 'vip' THEN 'private' WHEN 'private_room' THEN 'private' WHEN 'suite' THEN 'private'
 WHEN 'critical' THEN 'icu' WHEN 'critical_care' THEN 'icu' WHEN 'intensive_care' THEN 'icu'
 ELSE lower(btrim(coalesce(v,''))) END
$function$;

CREATE OR REPLACE FUNCTION public.read_bed_availability_count(v jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE k text; t text; n numeric;
BEGIN
 IF v IS NULL OR v='null'::jsonb OR v='""'::jsonb THEN RETURN NULL; END IF;
 IF jsonb_typeof(v)='object' THEN
  FOREACH k IN ARRAY ARRAY['available','count','beds','units','value'] LOOP
    n:=public.read_bed_availability_count(v->k);
    IF n IS NOT NULL THEN RETURN n::integer; END IF;
  END LOOP;
  RETURN NULL;
 END IF;
 IF jsonb_typeof(v) NOT IN ('number','string') THEN RETURN NULL; END IF;
 t:=btrim(v#>>'{}');
 IF t='' THEN RETURN 0; END IF;
 IF t !~ '^[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?$' THEN RETURN NULL; END IF;
 n:=greatest(0,round(t::numeric));
 IF n>2147483647 THEN RAISE EXCEPTION 'INVALID_BED_COUNT'; END IF;
 RETURN n::integer;
END $function$;

CREATE OR REPLACE FUNCTION public.project_hospital_bed_availability(a integer, i integer, s jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE remaining integer; total integer; result jsonb:='{}'; k text; cat text; v jsonb; n integer; chosen text;
BEGIN
 IF s IS NULL OR jsonb_typeof(s)<>'object' THEN s:='{}'; END IF;
 total:=coalesce(greatest(a,0),0);
 IF a IS NULL THEN total:=coalesce(public.read_bed_availability_count(s->'available'),0); END IF;
 remaining:=total;
 FOREACH cat IN ARRAY ARRAY['icu','private','maternity','pediatric','isolation','standard'] LOOP
  chosen:=CASE 
   WHEN s->cat IS NOT NULL AND s->cat<>'null'::jsonb THEN cat
   WHEN cat='private' AND s->'vip' IS NOT NULL AND s->'vip'<>'null'::jsonb THEN 'vip'
   WHEN cat='pediatric' AND s->'peds' IS NOT NULL AND s->'peds'<>'null'::jsonb THEN 'peds'
   WHEN cat='standard' AND s->'general' IS NOT NULL AND s->'general'<>'null'::jsonb THEN 'general'
   WHEN cat='standard' AND s->'ward' IS NOT NULL AND s->'ward'<>'null'::jsonb THEN 'ward'
   ELSE NULL END;
  n:=public.read_bed_availability_count(s->chosen);
  IF cat='icu' AND n IS NULL THEN n:=coalesce(greatest(i,0),0); END IF;
  IF cat='standard' AND n IS NULL THEN n:=remaining; END IF;
  n:=least(remaining,coalesce(n,0));
  IF n>0 THEN result:=result||jsonb_build_object(cat,n); END IF;
  remaining:=remaining-n;
 END LOOP;
 -- JSONB order is the input order the patient receives except numeric JS keys;
 -- support both by explicitly sorting array-index-like keys first.
 FOR k,v IN SELECT key,value FROM jsonb_each(s)
  ORDER BY CASE WHEN key ~ '^(0|[1-9][0-9]{0,9})$' THEN CASE WHEN key::numeric<4294967295 THEN 0 ELSE 1 END ELSE 1 END,
   CASE WHEN key ~ '^(0|[1-9][0-9]{0,9})$' THEN CASE WHEN key::numeric<4294967295 THEN key::numeric END END,
   octet_length(key),key COLLATE "C"
 LOOP
  cat:=public.normalize_bed_category_key(k);
  IF remaining<=0 THEN EXIT; END IF;
  IF cat='' OR result ? cat OR cat IN ('available','total','occupied','capacity','utilization','last_updated','updated_at','timestamp') THEN CONTINUE; END IF;
  n:=least(remaining,coalesce(public.read_bed_availability_count(v),0));
  IF n>0 THEN result:=result||jsonb_build_object(cat,n);remaining:=remaining-n; END IF;
 END LOOP;
 IF result='{}'::jsonb AND total>0 THEN result:=jsonb_build_object('standard',total);END IF;
 RETURN result;
END $function$;

CREATE OR REPLACE FUNCTION public.write_bed_snapshot_count(v jsonb, k text, n integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE entry jsonb; count_key text;
BEGIN
 IF k IS NULL THEN RETURN v; END IF;
 entry:=v->k;
 IF jsonb_typeof(entry)='object' THEN
  SELECT x INTO count_key FROM unnest(ARRAY['available','count','beds','units','value']) x WHERE public.read_bed_availability_count(entry->x) IS NOT NULL LIMIT 1;
  RETURN jsonb_set(v,ARRAY[k],jsonb_set(entry,ARRAY[coalesce(count_key,'available')],to_jsonb(n),true),true);
 END IF;
 RETURN jsonb_set(v,ARRAY[k],to_jsonb(n),true);
END $function$;

CREATE OR REPLACE FUNCTION public.resolve_bed_snapshot_key(s jsonb, c text)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE k text; keys text[];
BEGIN
 IF jsonb_typeof(s) IS DISTINCT FROM 'object' THEN RETURN NULL; END IF;
 SELECT array_agg(key ORDER BY key) INTO keys FROM jsonb_each(s)
 WHERE (public.normalize_bed_category_key(key)=c OR (c='pediatric' AND key='peds'))
   AND key NOT IN ('available','total','occupied','capacity','utilization','last_updated','updated_at','timestamp')
   AND public.read_bed_availability_count(value) IS NOT NULL;
 IF coalesce(cardinality(keys),0)>1 THEN RAISE EXCEPTION 'AMBIGUOUS_BED_BUCKET'; END IF;
 RETURN keys[1];
END $function$;

CREATE OR REPLACE FUNCTION public.apply_bed_inventory_delta(hid uuid, c text, q integer, release boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
AS $function$
DECLARE h public.hospitals%ROWTYPE; snap jsonb; chosen text; available int; icu int; room_count int; before_p jsonb; expected jsonb; new_count int;
BEGIN
 IF q<=0 THEN RAISE EXCEPTION 'INVALID_BED_QUANTITY'; END IF;
 SELECT * INTO h FROM public.hospitals WHERE id=hid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'UNKNOWN_HOSPITAL'; END IF;
 snap:=coalesce(h.bed_availability,'{}');
 available:=coalesce(h.available_beds,0);
 before_p:=public.project_hospital_bed_availability(h.available_beds,h.icu_beds_available,snap);
 room_count:=coalesce((before_p->>c)::int,0);
 icu:=coalesce((before_p->>'icu')::int,0);
 chosen:=public.resolve_bed_snapshot_key(snap,c);
 IF chosen IS NOT NULL AND public.read_bed_availability_count(snap->chosen) IS DISTINCT FROM room_count THEN
   RAISE EXCEPTION 'BED_CAPACITY_RECONCILIATION_REQUIRED';
 END IF;
 IF c NOT IN ('standard','icu') AND chosen IS NULL THEN RAISE EXCEPTION 'BED_BUCKET_MISSING'; END IF;
 IF release THEN
   IF available+q>h.total_beds THEN RAISE EXCEPTION 'BED_CAPACITY_RECONCILIATION_REQUIRED'; END IF;
   available:=available+q; new_count:=room_count+q;
 ELSE
   IF h.status<>'available' OR available<q THEN RAISE EXCEPTION 'BED_CAPACITY_EXHAUSTED'; END IF;
   IF room_count<q THEN RAISE EXCEPTION 'BED_CATEGORY_EXHAUSTED'; END IF;
   available:=available-q; new_count:=room_count-q;
 END IF;
 IF c='icu' THEN icu:=new_count; END IF;
 -- Preserve the exact snapshot entry and its metadata. Implicit standard/ICU
 -- becomes explicit only when there is no named entry.
 chosen:=coalesce(chosen,c);
 snap:=public.write_bed_snapshot_count(snap,chosen,new_count);
 snap:=public.write_bed_snapshot_count(snap,'available',available);
 snap:=public.write_bed_snapshot_count(snap,'total',h.total_beds);
 expected:=(before_p-c)||CASE WHEN new_count>0 THEN jsonb_build_object(c,new_count) ELSE '{}'::jsonb END;
 IF public.project_hospital_bed_availability(available,icu,snap) IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'BED_CAPACITY_RECONCILIATION_REQUIRED';
 END IF;
 UPDATE public.hospitals SET available_beds=available,icu_beds_available=icu,bed_availability=snap,last_availability_update=now() WHERE id=hid;
END $function$;

CREATE OR REPLACE FUNCTION public.resolve_bed_request_category(t text, s text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$ SELECT CASE
 WHEN nullif(btrim(t),'') IS NULL THEN CASE WHEN upper(coalesce(s,'')) LIKE '%ICU%' THEN 'icu' ELSE 'standard' END
 WHEN lower(btrim(t)) IN ('icu','icu bed','intensive care') THEN 'icu'
 WHEN lower(btrim(t)) IN ('standard','general','ward','standard bed') THEN 'standard'
 WHEN lower(btrim(t)) IN ('private','vip') THEN 'private'
 WHEN lower(btrim(t)) IN ('pediatric','peds') THEN 'pediatric'
 ELSE public.normalize_bed_category_key(t) END $function$;

CREATE OR REPLACE FUNCTION public.resolve_bed_request_quantity(v text)
 RETURNS integer
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$ BEGIN
 IF v IS NULL THEN RETURN 1; END IF;
 IF v !~ '^[1-9][0-9]{0,5}$' THEN RAISE EXCEPTION 'INVALID_BED_QUANTITY'; END IF;
 RETURN v::int; END $function$;

CREATE OR REPLACE FUNCTION public.guard_hospital_bed_capacity()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE reserved integer; cat text; k text;
BEGIN
 IF NEW.available_beds IS NOT DISTINCT FROM OLD.available_beds AND NEW.icu_beds_available IS NOT DISTINCT FROM OLD.icu_beds_available AND NEW.total_beds IS NOT DISTINCT FROM OLD.total_beds AND NEW.bed_availability IS NOT DISTINCT FROM OLD.bed_availability THEN RETURN NEW; END IF;
 IF NEW.available_beds IS NULL OR NEW.total_beds IS NULL OR NEW.icu_beds_available IS NULL OR NEW.available_beds<0 OR NEW.icu_beds_available<0 OR NEW.icu_beds_available>NEW.available_beds THEN RAISE EXCEPTION 'INVALID_BED_AVAILABILITY'; END IF;
 SELECT coalesce(sum(public.resolve_bed_request_quantity(e.bed_count)),0) INTO reserved
 FROM public.emergency_requests e WHERE e.hospital_id=NEW.id AND e.service_type='bed'
 AND (e.status IN ('accepted','arrived','in_progress') OR e.card_bed_hold_intent_id IS NOT NULL);
 IF NEW.total_beds < NEW.available_beds + reserved THEN RAISE EXCEPTION 'BED_TOTAL_BELOW_RESERVATIONS'; END IF;
 FOR cat IN SELECT DISTINCT public.resolve_bed_request_category(e.bed_type,e.specialty) FROM public.emergency_requests e WHERE e.hospital_id=NEW.id AND e.service_type='bed'
 AND (e.status IN ('accepted','arrived','in_progress') OR e.card_bed_hold_intent_id IS NOT NULL) LOOP
  
  k:=public.resolve_bed_snapshot_key(OLD.bed_availability,cat);
  IF (k IS NULL AND cat NOT IN ('standard','icu')) OR (k IS NOT NULL AND public.resolve_bed_snapshot_key(NEW.bed_availability,cat) IS DISTINCT FROM k) THEN RAISE EXCEPTION 'BED_RESERVED_CATEGORY_IMMUTABLE'; END IF;
 END LOOP;
 RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.resolve_bed_category_quote(hid uuid, cat text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE h public.hospitals%ROWTYPE; p public.room_pricing%ROWTYPE; v numeric; v_source text; k text; raw text; v_row uuid;
BEGIN
 SELECT * INTO h FROM public.hospitals WHERE id=hid;
 IF NOT FOUND THEN RAISE EXCEPTION 'UNKNOWN_HOSPITAL'; END IF;
 FOREACH k IN ARRAY ARRAY['price','base_price','price_per_night'] LOOP
  raw:=h.bed_availability->cat->>k;
  IF raw ~ '^[0-9]+(.[0-9]+)?$' THEN v:=raw::numeric;v_source:='hospital_room_snapshot';EXIT; END IF;
 END LOOP;
 IF v IS NULL THEN
  SELECT * INTO p FROM public.room_pricing WHERE (hospital_id=hid OR hospital_id IS NULL) AND
    CASE WHEN lower(btrim(room_type)) IN ('general','ward','shared','standard_bed') THEN 'standard'
    WHEN lower(btrim(room_type)) IN ('vip','private_room','suite') THEN 'private'
    WHEN lower(btrim(room_type)) IN ('critical','critical_care','intensive_care') THEN 'icu'
    ELSE lower(btrim(room_type)) END = cat
    AND price_per_night>=0
    ORDER BY CASE WHEN hospital_id=hid THEN 0 ELSE 1 END,room_type,updated_at DESC NULLS LAST,created_at DESC,id LIMIT 1;
  IF FOUND THEN v:=p.price_per_night;v_row:=p.id;v_source:=CASE WHEN p.hospital_id IS NULL THEN 'global_room_pricing' ELSE 'hospital_room_pricing' END; END IF;
 END IF;
 IF v IS NULL AND h.base_price IS NOT NULL AND h.base_price>=0 THEN v:=h.base_price;v_source:='hospital_base_price_fallback';END IF;
 IF v IS NULL THEN RAISE EXCEPTION 'ROOM_PRICE_UNAVAILABLE'; END IF;
 RETURN jsonb_build_object('total_cost',round(v,2),'base_cost',v,'distance_surcharge',0,'currency','USD','pricing_service_type','bed','pricing_resolved_service_type','bed','pricing_source',v_source,'pricing_is_fallback',v_source IN ('global_room_pricing','hospital_base_price_fallback'),'pricing_row_id',v_row,'bed_type',cat);
END $function$;

CREATE OR REPLACE FUNCTION public.hold_card_bed(p_payment_intent_id text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE p payments%ROWTYPE; r emergency_requests%ROWTYPE;
BEGIN
 IF coalesce(current_setting('request.jwt.claims',true),'{}')::jsonb->>'role' IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Unauthorized'; END IF;
 SELECT * INTO p FROM payments WHERE stripe_payment_intent_id=p_payment_intent_id FOR UPDATE;
 IF NOT FOUND OR p.payment_method IS DISTINCT FROM 'card' OR p.status IS DISTINCT FROM 'pending' THEN RAISE EXCEPTION 'INVALID_CARD_HOLD'; END IF;
 SELECT * INTO r FROM emergency_requests WHERE id=p.emergency_request_id FOR UPDATE;
 IF NOT FOUND OR r.payment_id IS DISTINCT FROM p.id OR r.status IS DISTINCT FROM 'pending_approval' OR r.payment_status IS DISTINCT FROM 'pending' THEN RAISE EXCEPTION 'INVALID_CARD_HOLD'; END IF;
 IF r.service_type IS DISTINCT FROM 'bed' THEN RETURN true; END IF;
 IF r.card_bed_hold_intent_id=p_payment_intent_id THEN IF r.card_bed_hold_expires_at<=now() THEN RAISE EXCEPTION 'CARD_HOLD_EXPIRED'; END IF; RETURN true; END IF;
 IF r.card_bed_hold_intent_id IS NOT NULL THEN RAISE EXCEPTION 'CARD_HOLD_CONFLICT'; END IF;
 UPDATE emergency_requests SET card_bed_hold_intent_id=p_payment_intent_id,card_bed_hold_expires_at=now()+interval '15 minutes' WHERE id=r.id;
 RETURN true;
END $function$;

CREATE OR REPLACE FUNCTION public.release_cancelled_card_bed_hold(pi text, proof jsonb)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE p payments%ROWTYPE; r emergency_requests%ROWTYPE;
BEGIN
 IF coalesce(current_setting('request.jwt.claims',true),'{}')::jsonb->>'role' IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Unauthorized'; END IF;
 SELECT * INTO p FROM payments WHERE stripe_payment_intent_id=pi FOR UPDATE;
 IF NOT FOUND OR p.status='completed' THEN RAISE EXCEPTION 'INVALID_CARD_RELEASE'; END IF;
 SELECT * INTO r FROM emergency_requests WHERE id=p.emergency_request_id FOR UPDATE;
 IF NOT FOUND OR r.payment_id IS DISTINCT FROM p.id OR r.status NOT IN ('cancelled','payment_declined') THEN RAISE EXCEPTION 'INVALID_CARD_RELEASE'; END IF;
 IF proof->>'id' IS DISTINCT FROM pi AND proof->>'payment_intent' IS DISTINCT FROM pi THEN RAISE EXCEPTION 'INVALID_PROVIDER_PROOF'; END IF;
 IF proof->>'status' IS DISTINCT FROM 'canceled' AND NOT (coalesce(proof->>'object','')='refund' AND coalesce(proof->>'status','')='succeeded' AND coalesce(proof->>'amount','')=(round(p.amount*100)::bigint)::text AND proof->>'payment_intent'=pi) THEN RAISE EXCEPTION 'INVALID_PROVIDER_PROOF'; END IF;
 UPDATE payments SET status=CASE WHEN proof->>'object'='refund' THEN 'refunded' ELSE 'failed' END,provider_response=proof WHERE id=p.id;
 UPDATE emergency_requests SET card_bed_hold_intent_id=NULL,card_bed_hold_expires_at=NULL,payment_status=CASE WHEN proof->>'object'='refund' THEN 'refunded' ELSE 'failed' END WHERE id=r.id AND card_bed_hold_intent_id=pi;
 RETURN true;
END $function$;

CREATE OR REPLACE FUNCTION public.claim_card_bed_reconciliation(pi text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE p payments%ROWTYPE; r emergency_requests%ROWTYPE;
BEGIN
 IF coalesce(current_setting('request.jwt.claims',true),'{}')::jsonb->>'role' IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Unauthorized'; END IF;
 SELECT * INTO p FROM payments WHERE stripe_payment_intent_id=pi FOR UPDATE;
 IF NOT FOUND OR p.payment_method IS DISTINCT FROM 'card' OR p.status IN ('completed','refunded') THEN RETURN jsonb_build_object('eligible',false); END IF;
 SELECT * INTO r FROM emergency_requests WHERE id=p.emergency_request_id FOR UPDATE;
 IF NOT FOUND OR r.payment_id IS DISTINCT FROM p.id OR r.service_type IS DISTINCT FROM 'bed' OR r.card_bed_hold_intent_id IS DISTINCT FROM pi THEN RETURN jsonb_build_object('eligible',false); END IF;
 IF r.status='pending_approval' THEN
   IF r.card_bed_hold_expires_at IS NULL OR r.card_bed_hold_expires_at>now() THEN RETURN jsonb_build_object('eligible',false); END IF;
   PERFORM public.set_emergency_transition_context('card_bed_reconciliation','checkout_expired',NULL,'service_role',jsonb_build_object('payment_id',p.id),true);
   UPDATE emergency_requests SET status='cancelled',updated_at=now() WHERE id=r.id;
 ELSIF r.status NOT IN ('cancelled','payment_declined') THEN RETURN jsonb_build_object('eligible',false);
 END IF;
 RETURN jsonb_build_object('eligible',true,'paymentId',p.id,'requestId',r.id,'userId',p.user_id,'organizationId',p.organization_id,'amount',round(p.amount*100)::bigint,'currency',lower(p.currency));
END $function$;

CREATE OR REPLACE FUNCTION public.list_card_bed_reconciliations(p_limit integer DEFAULT 25)
RETURNS TABLE(intent_id text) LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb->>'role' IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;
  RETURN QUERY SELECT e.card_bed_hold_intent_id
  FROM public.emergency_requests e
  WHERE e.service_type='bed' AND e.card_bed_hold_intent_id IS NOT NULL
    AND (e.status IN ('cancelled','payment_declined') OR
        (e.status='pending_approval' AND e.card_bed_hold_expires_at<=now()))
  ORDER BY e.card_bed_hold_expires_at,e.id LIMIT least(greatest(coalesce(p_limit,25),1),100);
END $$;

CREATE FUNCTION public.adjust_hospital_bed_availability(a integer,i integer,t integer,s jsonb,na integer,ni integer,nt integer) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
 oldp jsonb; expected jsonb; snap jsonb; newa integer; newi integer; newt integer; standard integer; rest integer; sk text; ik text; k text; v jsonb;
BEGIN
 oldp:=project_hospital_bed_availability(a,i,s);
 snap:=coalesce(s,'{}');
 newa:=coalesce(na,a,0);newi:=coalesce(ni,(oldp->>'icu')::integer,0);newt:=coalesce(nt,t,newa);
 IF newa<0 OR newi<0 OR newt<newa OR newi>newa THEN RAISE EXCEPTION 'INVALID_BED_AVAILABILITY'; END IF;
 -- Only projected, explicitly configured sibling counts are retained. Legacy aggregate-only adjustment
 -- changes standard free stock, never repartitions ICU/private/custom stock silently.
 SELECT coalesce(sum(value::integer),0) INTO rest FROM jsonb_each_text(oldp) WHERE key NOT IN ('standard','icu');
 standard:=newa-newi-rest;
 IF standard<0 THEN RAISE EXCEPTION 'BED_CATEGORY_ALLOCATION_REQUIRED'; END IF;
 sk:=CASE WHEN snap ? 'standard' THEN 'standard' WHEN snap ? 'general' THEN 'general' WHEN snap ? 'ward' THEN 'ward' ELSE 'standard' END;
 ik:='icu';
 snap:=write_bed_snapshot_count(snap,sk,standard);
 snap:=write_bed_snapshot_count(snap,ik,newi);
 snap:=write_bed_snapshot_count(snap,'available',newa);
 snap:=write_bed_snapshot_count(snap,'total',newt);
 expected:=
 (oldp - 'standard' - 'icu') ||
 CASE WHEN standard>0 THEN jsonb_build_object('standard',standard) ELSE '{}'::jsonb END ||
 CASE WHEN newi>0 THEN jsonb_build_object('icu',newi) ELSE '{}'::jsonb END;
 IF project_hospital_bed_availability(newa,newi,snap) IS DISTINCT FROM expected THEN RAISE EXCEPTION 'BED_CATEGORY_ALLOCATION_REQUIRED'; END IF;
 RETURN jsonb_build_object('available_beds',newa,'icu_beds_available',newi,'total_beds',newt,'bed_availability',snap);
END $$;

REVOKE ALL ON FUNCTION public.hold_card_bed(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.hold_card_bed(text) TO service_role;
REVOKE ALL ON FUNCTION public.release_cancelled_card_bed_hold(text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.release_cancelled_card_bed_hold(text,jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.claim_card_bed_reconciliation(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_card_bed_reconciliation(text) TO service_role;
REVOKE ALL ON FUNCTION public.apply_bed_inventory_delta(uuid,text,integer,boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.resolve_bed_category_quote(uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_hospital_bed_capacity() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.list_card_bed_reconciliations(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_card_bed_reconciliations(integer) TO service_role;

-- AMBULANCE DISPATCH RPC FUNCTIONS
-- Part of Master System Improvement Plan - Phase 1 Critical Emergency Flow Fixes

-- 1. Get Available Ambulances
CREATE OR REPLACE FUNCTION public.get_available_ambulances(
    p_hospital_id UUID DEFAULT NULL,
    p_radius_km INTEGER DEFAULT 50,
    p_specialty TEXT DEFAULT NULL
)
RETURNS TABLE (
    id UUID,
    call_sign TEXT,
    status TEXT,
    hospital_id UUID,
    vehicle_number TEXT,
    base_price NUMERIC,
    crew JSONB,
    type TEXT,
    profile_id UUID,
    display_id TEXT,
    created_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ
) AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
BEGIN
    SELECT actor.role, actor.organization_id
    INTO v_actor_role, v_actor_org_id
    FROM public.profiles actor
    WHERE actor.id = v_actor_id;

    IF v_actor_id IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    RETURN QUERY
    SELECT 
        a.id,
        a.call_sign,
        a.status,
        a.hospital_id,
        a.vehicle_number,
        a.base_price,
        a.crew,
        a.type,
        a.profile_id,
        a.display_id,
        a.created_at,
        a.updated_at
    FROM public.ambulances a
    LEFT JOIN public.hospitals hospital ON hospital.id = a.hospital_id
    WHERE a.status = 'available'
        AND (p_hospital_id IS NULL OR a.hospital_id = p_hospital_id)
        AND (
            v_actor_role = 'admin'
            OR (
                v_actor_org_id IS NOT NULL
                AND COALESCE(a.organization_id, hospital.organization_id) = v_actor_org_id
            )
        );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;


-- 2. Update Ambulance Status
CREATE OR REPLACE FUNCTION public.update_ambulance_status(
    p_ambulance_id UUID,
    p_status TEXT,
    p_location JSONB DEFAULT NULL,
    p_eta TIMESTAMPTZ DEFAULT NULL,
    p_current_call UUID DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_hospital_id UUID;
    v_previous_status TEXT;
    v_location GEOMETRY;
    v_result JSONB;
BEGIN
    IF NOT v_is_service_role THEN
        RAISE EXCEPTION 'Legacy ambulance status mutation is restricted to service_role';
    END IF;

    -- Validate status
    IF p_status NOT IN ('available', 'dispatched', 'en_route', 'on_scene', 'returning', 'maintenance', 'offline') THEN
        RETURN jsonb_build_object('error', 'Invalid status', 'code', 'INVALID_STATUS');
    END IF;
    
    -- Get current hospital for validation
    SELECT hospital_id, status INTO v_hospital_id, v_previous_status
    FROM public.ambulances 
    WHERE id = p_ambulance_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('error', 'Ambulance not found', 'code', 'AMBULANCE_NOT_FOUND');
    END IF;

    IF p_location IS NOT NULL THEN
        IF jsonb_typeof(p_location) <> 'object'
           OR NULLIF(p_location->>'lat', '') IS NULL
           OR NULLIF(p_location->>'lng', '') IS NULL THEN
            RETURN jsonb_build_object('error', 'Invalid location', 'code', 'INVALID_LOCATION');
        END IF;

        v_location := ST_SetSRID(
            ST_MakePoint(
                (p_location->>'lng')::DOUBLE PRECISION,
                (p_location->>'lat')::DOUBLE PRECISION
            ),
            4326
        );
    END IF;
    
    -- Update ambulance
    UPDATE public.ambulances 
    SET 
        status = p_status,
        location = COALESCE(v_location, location),
        eta = COALESCE(p_eta, eta),
        current_call = COALESCE(p_current_call, current_call),
        updated_at = NOW()
    WHERE id = p_ambulance_id;
    
    -- If ambulance was dispatched, update hospital availability
    IF p_status = 'dispatched' AND v_previous_status = 'available' THEN
        UPDATE public.hospitals 
        SET available_ambulances = GREATEST(0, available_ambulances - 1)
        WHERE id = v_hospital_id;
    END IF;
    
    -- If ambulance returned to available, update hospital availability
    IF p_status = 'available' AND v_previous_status <> 'available' THEN
        UPDATE public.hospitals 
        SET available_ambulances = available_ambulances + 1
        WHERE id = v_hospital_id;
    END IF;
    
    v_result := jsonb_build_object(
        'success', true,
        'ambulance_id', p_ambulance_id,
        'status', p_status,
        'updated_at', NOW()
    );
    
    RETURN v_result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 3. Assign Ambulance to Emergency
CREATE OR REPLACE FUNCTION public.assign_ambulance_to_emergency(
    p_emergency_request_id UUID,
    p_ambulance_id UUID,
    p_priority INTEGER DEFAULT 1
)
RETURNS JSONB AS $$
DECLARE
    v_ambulance_status TEXT;
    v_hospital_id UUID;
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'assign_ambulance_to_emergency', true);
    PERFORM set_config('ivisit.transition_reason', 'manual_ambulance_assignment', true);
    PERFORM set_config(
        'ivisit.transition_metadata',
        jsonb_build_object('priority', p_priority, 'ambulance_id', p_ambulance_id)::TEXT,
        true
    );

    -- 1. Get current ambulance state
    SELECT a.status, a.hospital_id INTO v_ambulance_status, v_hospital_id
    FROM public.ambulances a
    WHERE a.id = p_ambulance_id;
    
    IF v_ambulance_status IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Ambulance not found', 'code', 'AMBULANCE_NOT_FOUND');
    END IF;

    -- 2. Validate availability
    IF v_ambulance_status != 'available' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Ambulance not available', 'code', 'AMBULANCE_UNAVAILABLE', 'current_status', v_ambulance_status);
    END IF;
    
    -- 3. Atomic Assignment
    UPDATE public.ambulances 
    SET status = 'dispatched', current_call = p_emergency_request_id, updated_at = NOW()
    WHERE id = p_ambulance_id;
    
    UPDATE public.emergency_requests 
    SET ambulance_id = p_ambulance_id, updated_at = NOW()
    WHERE id = p_emergency_request_id;
    
    RETURN jsonb_build_object(
        'success', true,
        'ambulance_id', p_ambulance_id,
        'emergency_request_id', p_emergency_request_id,
        'assigned_at', NOW()
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 4. Auto-Assign Best Ambulance
CREATE OR REPLACE FUNCTION public.auto_assign_ambulance(
    p_emergency_request_id UUID,
    p_max_distance_km INTEGER DEFAULT 50,
    p_specialty_required TEXT DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_user_location GEOMETRY;
    v_hospital_id UUID;
    v_request_status TEXT;
    v_best_ambulance_id UUID;
    v_best_distance NUMERIC;
    v_result JSONB;
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'auto_assign_ambulance', true);
    PERFORM set_config('ivisit.transition_reason', 'auto_ambulance_assignment', true);
    PERFORM set_config(
        'ivisit.transition_metadata',
        jsonb_build_object(
            'max_distance_km', p_max_distance_km,
            'specialty_required', p_specialty_required
        )::TEXT,
        true
    );

    SELECT request.patient_location, request.hospital_id, request.status
    INTO v_user_location, v_hospital_id, v_request_status
    FROM public.emergency_requests request
    WHERE request.id = p_emergency_request_id;

    IF NOT FOUND OR v_request_status <> 'in_progress' OR v_user_location IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Emergency request is not dispatch ready',
            'auto_assigned', false
        );
    END IF;
    
    -- Find best available ambulance
    SELECT 
        a.id, 
        ST_Distance(
            a.location::geography,
            v_user_location::geography
        ) as distance
    INTO v_best_ambulance_id, v_best_distance
    FROM public.ambulances a
    WHERE a.status = 'available'
        AND a.hospital_id = v_hospital_id
        AND a.current_call IS NULL
        AND a.profile_id IS NOT NULL
        AND a.location IS NOT NULL
        AND ST_DWithin(
            a.location::geography,
            v_user_location::geography,
            p_max_distance_km * 1000
        )
    ORDER BY distance
    LIMIT 1;
    
    -- If ambulance found, assign it
    IF v_best_ambulance_id IS NOT NULL THEN
        -- Update ambulance status
        UPDATE public.ambulances 
        SET 
            status = 'dispatched',
            current_call = p_emergency_request_id,
            updated_at = NOW()
        WHERE id = v_best_ambulance_id;
        
        -- Assignment is an offer. Responder acceptance is owned by the
        -- hardened command installed later in this pillar set.
        UPDATE public.emergency_requests 
        SET 
            ambulance_id = v_best_ambulance_id,
            updated_at = NOW()
        WHERE id = p_emergency_request_id;
        
        v_result := jsonb_build_object(
            'success', true,
            'ambulance_id', v_best_ambulance_id,
            'distance', v_best_distance,
            'auto_assigned', true
        );
    ELSE
        v_result := jsonb_build_object(
            'success', false,
            'error', 'No available ambulances found',
            'auto_assigned', false
        );
    END IF;
    
    RETURN v_result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 5. Validate Emergency Request
CREATE OR REPLACE FUNCTION public.validate_emergency_request(
    p_user_id UUID,
    p_request_data JSONB
)
RETURNS JSONB AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_hospital_id UUID;
    v_patient_location JSONB;
    v_hospital_available BOOLEAN;
    v_result JSONB;
BEGIN
    -- Extract required fields
    v_hospital_id := (p_request_data->>'hospital_id')::UUID;
    v_patient_location := p_request_data->'patient_location';
    
    -- Validate hospital exists and is available
    SELECT (available_beds > 0 AND status = 'active') INTO v_hospital_available
    FROM public.hospitals 
    WHERE id = v_hospital_id;
    
    IF NOT v_hospital_available THEN
        RETURN jsonb_build_object(
            'valid', false,
            'error', 'Hospital not available',
            'code', 'HOSPITAL_UNAVAILABLE'
        );
    END IF;
    
    -- Validate patient location
    IF v_patient_location IS NULL OR 
       v_patient_location->>'lat' IS NULL OR 
       v_patient_location->>'lng' IS NULL THEN
        RETURN jsonb_build_object(
            'valid', false,
            'error', 'Invalid patient location',
            'code', 'INVALID_LOCATION'
        );
    END IF;
    
    -- Check for duplicate emergencies
    IF EXISTS (
        SELECT 1 FROM public.emergency_requests 
        WHERE user_id = p_user_id 
        AND status IN ('pending_approval', 'in_progress', 'accepted', 'arrived')
        AND created_at > NOW() - INTERVAL '1 hour'
    ) THEN
        RETURN jsonb_build_object(
            'valid', false,
            'error', 'Duplicate emergency request',
            'code', 'DUPLICATE_EMERGENCY'
        );
    END IF;
    
    v_result := jsonb_build_object(
        'valid', true,
        'hospital_id', v_hospital_id,
        'patient_location', v_patient_location
    );
    
    RETURN v_result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 6. Check Hospital Capacity
CREATE OR REPLACE FUNCTION public.check_hospital_capacity(
    p_hospital_id UUID,
    p_required_beds INTEGER DEFAULT 1,
    p_specialty TEXT DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_available_beds INTEGER;
    v_icu_beds INTEGER;
    v_total_beds INTEGER;
    v_result JSONB;
BEGIN
    -- Get hospital capacity information
    SELECT 
        available_beds,
        icu_beds_available,
        total_beds
    INTO v_available_beds, v_icu_beds, v_total_beds
    FROM public.hospitals 
    WHERE id = p_hospital_id;
    
    -- Check capacity
    IF v_available_beds < p_required_beds THEN
        v_result := jsonb_build_object(
            'available', false,
            'error', 'Insufficient bed capacity',
            'available_beds', v_available_beds,
            'required_beds', p_required_beds,
            'code', 'INSUFFICIENT_CAPACITY'
        );
    ELSIF p_specialty = 'ICU' AND v_icu_beds < p_required_beds THEN
        v_result := jsonb_build_object(
            'available', false,
            'error', 'Insufficient ICU capacity',
            'icu_beds_available', v_icu_beds,
            'required_beds', p_required_beds,
            'code', 'INSUFFICIENT_ICU'
        );
    ELSE
        v_result := jsonb_build_object(
            'available', true,
            'available_beds', v_available_beds,
            'icu_beds_available', v_icu_beds,
            'total_beds', v_total_beds
        );
    END IF;
    
    RETURN v_result;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;

-- 7. Calculate Emergency Priority
CREATE OR REPLACE FUNCTION public.calculate_emergency_priority(
    p_request_data JSONB,
    p_user_medical_profile JSONB DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_priority INTEGER := 1; -- Default priority
    v_urgency_score INTEGER := 0;
    v_medical_urgency INTEGER := 0;
    v_result JSONB;
BEGIN
    -- Calculate urgency based on request data
    IF p_request_data->>'severity' = 'critical' THEN
        v_urgency_score := v_urgency_score + 3;
    ELSIF p_request_data->>'severity' = 'urgent' THEN
        v_urgency_score := v_urgency_score + 2;
    ELSIF p_request_data->>'severity' = 'moderate' THEN
        v_urgency_score := v_urgency_score + 1;
    END IF;
    
    -- Calculate medical urgency if profile available
    IF p_user_medical_profile IS NOT NULL THEN
        IF p_user_medical_profile->>'conditions' IS NOT NULL THEN
            v_medical_urgency := v_medical_urgency + 1;
        END IF;
        
        IF p_user_medical_profile->>'allergies' IS NOT NULL AND 
           p_user_medical_profile->>'allergies' != '' THEN
            v_medical_urgency := v_medical_urgency + 1;
        END IF;
    END IF;
    
    -- Calculate final priority (1-5 scale)
    v_priority := LEAST(5, GREATEST(1, 1 + v_urgency_score + v_medical_urgency));
    
    v_result := jsonb_build_object(
        'priority', v_priority,
        'urgency_score', v_urgency_score,
        'medical_urgency', v_medical_urgency,
        'calculated_at', NOW()
    );
    
    RETURN v_result;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;

-- The quote is authoritative even when an organization has not configured an
-- exact service tier. Missing configuration must never block emergency intake:
-- an exact tier wins when present, otherwise a server-owned generic fallback
-- becomes the definitive user price for the request.
CREATE OR REPLACE FUNCTION public.resolve_emergency_pricing(
    p_service_type TEXT,
    p_hospital_id UUID DEFAULT NULL,
    p_ambulance_type TEXT DEFAULT NULL,
    p_distance_km NUMERIC DEFAULT 0
)
RETURNS JSONB AS $$
DECLARE
    v_service_key TEXT := BTRIM(
        REGEXP_REPLACE(LOWER(COALESCE(p_service_type, '')), '[^a-z0-9]+', '_', 'g'),
        '_'
    );
    v_ambulance_key TEXT := BTRIM(
        REGEXP_REPLACE(LOWER(COALESCE(p_ambulance_type, '')), '[^a-z0-9]+', '_', 'g'),
        '_'
    );
    v_requested_service_type TEXT := NULL;
    v_resolved_service_type TEXT := NULL;
    v_hospital_service_price NUMERIC := NULL;
    v_hospital_base_price NUMERIC := NULL;
    v_global_service_price NUMERIC := NULL;
    v_pricing_row_id UUID := NULL;
    v_hospital_pricing_row_id UUID := NULL;
    v_global_pricing_row_id UUID := NULL;
    v_pricing_source TEXT := NULL;
    v_pricing_is_fallback BOOLEAN := FALSE;
    v_default_base_price NUMERIC := 100;
    v_base_price NUMERIC := NULL;
    v_distance_surcharge NUMERIC := 0;
    v_total NUMERIC := NULL;
BEGIN
    -- Only ambulance requests may use an ambulance-tier hint. This prevents
    -- stale transport data on a bed request from changing its service price.
    IF v_service_key IN (
        'ambulance', 'emergency', 'emergency_transport',
        'ambulance_basic', 'basic', 'bls', 'standard', 'basic_life_support',
        'ambulance_advanced', 'advanced', 'als', 'cardiac',
        'advanced_life_support', 'ambulance_critical', 'critical', 'cct',
        'icu', 'intensive', 'critical_care', 'critical_care_transport'
    ) OR v_service_key LIKE 'ambulance_%' THEN
        -- Keep transport terminology flexible at the boundary while storing
        -- and pricing against the stable service_pricing vocabulary.
        IF v_ambulance_key IN (
            'ambulance', 'ambulance_basic', 'basic', 'bls', 'standard',
            'basic_life_support'
        ) THEN
            v_requested_service_type := 'ambulance';
        ELSIF v_ambulance_key IN (
            'ambulance_advanced', 'advanced', 'als', 'cardiac',
            'advanced_life_support'
        ) THEN
            v_requested_service_type := 'ambulance_advanced';
        ELSIF v_ambulance_key IN (
            'ambulance_critical', 'critical', 'cct', 'icu', 'intensive',
            'critical_care', 'critical_care_transport'
        ) THEN
            v_requested_service_type := 'ambulance_critical';
        ELSIF v_service_key IN (
            'ambulance', 'emergency', 'emergency_transport',
            'ambulance_basic', 'basic', 'bls', 'standard', 'basic_life_support'
        ) THEN
            v_requested_service_type := 'ambulance';
        ELSIF v_service_key IN (
            'ambulance_advanced', 'advanced', 'als', 'cardiac',
            'advanced_life_support'
        ) THEN
            v_requested_service_type := 'ambulance_advanced';
        ELSIF v_service_key IN (
            'ambulance_critical', 'critical', 'cct', 'icu', 'intensive',
            'critical_care', 'critical_care_transport'
        ) THEN
            v_requested_service_type := 'ambulance_critical';
        END IF;
    END IF;

    IF v_requested_service_type IS NOT NULL
       OR v_service_key LIKE 'ambulance_%'
       OR v_service_key IN ('ambulance', 'emergency', 'emergency_transport') THEN
        -- An unrecognised ambulance label must still keep the emergency moving.
        -- It receives the generic server rate rather than a fabricated client price.
        IF v_requested_service_type IS NULL THEN
            v_requested_service_type := 'ambulance';
            v_pricing_is_fallback := TRUE;
        END IF;

        -- Organization-configured tier pricing is the first choice.
        IF p_hospital_id IS NOT NULL THEN
            SELECT pricing.id, pricing.base_price
            INTO v_pricing_row_id, v_hospital_service_price
            FROM public.service_pricing pricing
            WHERE pricing.hospital_id = p_hospital_id
              AND LOWER(BTRIM(pricing.service_type)) = v_requested_service_type
              AND COALESCE(pricing.base_price, 0) > 0
            ORDER BY pricing.updated_at DESC NULLS LAST, pricing.created_at DESC
            LIMIT 1;

            SELECT hospital.base_price
            INTO v_hospital_base_price
            FROM public.hospitals hospital
            WHERE hospital.id = p_hospital_id;
        END IF;

        IF v_hospital_service_price IS NOT NULL THEN
            v_base_price := v_hospital_service_price;
            v_resolved_service_type := v_requested_service_type;
            v_pricing_source := CASE
                WHEN v_requested_service_type = 'ambulance'
                    THEN 'hospital_service_pricing'
                ELSE 'hospital_tier_pricing'
            END;
        ELSE
            -- A platform tier baseline remains more specific than an
            -- organization-level generic ambulance rate.
            SELECT pricing.id, pricing.base_price
            INTO v_pricing_row_id, v_global_service_price
            FROM public.service_pricing pricing
            WHERE pricing.hospital_id IS NULL
              AND LOWER(BTRIM(pricing.service_type)) = v_requested_service_type
              AND COALESCE(pricing.base_price, 0) > 0
            ORDER BY pricing.updated_at DESC NULLS LAST, pricing.created_at DESC
            LIMIT 1;

            IF v_global_service_price IS NOT NULL THEN
                v_base_price := v_global_service_price;
                v_resolved_service_type := v_requested_service_type;
                v_pricing_source := CASE
                    WHEN v_requested_service_type = 'ambulance'
                        THEN 'global_service_pricing'
                    ELSE 'global_tier_pricing'
                END;
                v_pricing_is_fallback := TRUE;
            ELSE
                -- The organization did not assert an exact price. Preserve
                -- continuity with the generic ambulance hierarchy, but make
                -- its fallback provenance explicit to every caller.
                v_pricing_is_fallback := TRUE;

                IF p_hospital_id IS NOT NULL THEN
                    SELECT pricing.id, pricing.base_price
                    INTO v_pricing_row_id, v_hospital_service_price
                    FROM public.service_pricing pricing
                    WHERE pricing.hospital_id = p_hospital_id
                      AND LOWER(BTRIM(pricing.service_type)) = 'ambulance'
                      AND COALESCE(pricing.base_price, 0) > 0
                    ORDER BY pricing.updated_at DESC NULLS LAST, pricing.created_at DESC
                    LIMIT 1;
                END IF;

                IF v_hospital_service_price IS NOT NULL THEN
                    v_base_price := v_hospital_service_price;
                    v_resolved_service_type := 'ambulance';
                    v_pricing_source := 'hospital_generic_ambulance_fallback';
                ELSIF NULLIF(v_hospital_base_price, 0) IS NOT NULL THEN
                    v_pricing_row_id := NULL;
                    v_base_price := v_hospital_base_price;
                    v_resolved_service_type := 'ambulance';
                    v_pricing_source := 'hospital_base_price_fallback';
                ELSE
                    SELECT pricing.id, pricing.base_price
                    INTO v_pricing_row_id, v_global_service_price
                    FROM public.service_pricing pricing
                    WHERE pricing.hospital_id IS NULL
                      AND LOWER(BTRIM(pricing.service_type)) = 'ambulance'
                      AND COALESCE(pricing.base_price, 0) > 0
                    ORDER BY pricing.updated_at DESC NULLS LAST, pricing.created_at DESC
                    LIMIT 1;

                    IF v_global_service_price IS NOT NULL THEN
                        v_base_price := v_global_service_price;
                        v_resolved_service_type := 'ambulance';
                        v_pricing_source := 'global_generic_ambulance_fallback';
                    ELSE
                        v_pricing_row_id := NULL;
                        v_base_price := 150;
                        v_resolved_service_type := 'ambulance';
                        v_pricing_source := 'default_ambulance_fallback';
                    END IF;
                END IF;
            END IF;
        END IF;
    ELSE
        -- Preserve the established non-ambulance hierarchy unchanged.
        v_requested_service_type := COALESCE(NULLIF(v_service_key, ''), 'consultation');
        v_default_base_price := CASE
            WHEN v_requested_service_type IN ('bed', 'bed_booking') THEN 200
            ELSE 100
        END;

        IF p_hospital_id IS NOT NULL THEN
            SELECT pricing.id, pricing.base_price
            INTO v_hospital_pricing_row_id, v_hospital_service_price
            FROM public.service_pricing pricing
            WHERE pricing.hospital_id = p_hospital_id
              AND LOWER(BTRIM(pricing.service_type)) = v_requested_service_type
              AND COALESCE(pricing.base_price, 0) > 0
            ORDER BY pricing.updated_at DESC NULLS LAST, pricing.created_at DESC
            LIMIT 1;

            SELECT hospital.base_price
            INTO v_hospital_base_price
            FROM public.hospitals hospital
            WHERE hospital.id = p_hospital_id;
        END IF;

        SELECT pricing.id, pricing.base_price
        INTO v_global_pricing_row_id, v_global_service_price
        FROM public.service_pricing pricing
        WHERE pricing.hospital_id IS NULL
          AND LOWER(BTRIM(pricing.service_type)) = v_requested_service_type
          AND COALESCE(pricing.base_price, 0) > 0
        ORDER BY pricing.updated_at DESC NULLS LAST, pricing.created_at DESC
        LIMIT 1;

        v_base_price := COALESCE(
            NULLIF(v_hospital_service_price, 0),
            NULLIF(v_hospital_base_price, 0),
            NULLIF(v_global_service_price, 0),
            v_default_base_price
        );
        v_resolved_service_type := v_requested_service_type;
        v_pricing_source := CASE
            WHEN NULLIF(v_hospital_service_price, 0) IS NOT NULL THEN 'hospital_service_pricing'
            WHEN NULLIF(v_hospital_base_price, 0) IS NOT NULL THEN 'hospital_base_price_fallback'
            WHEN NULLIF(v_global_service_price, 0) IS NOT NULL THEN 'global_service_pricing'
            ELSE 'default_service_fallback'
        END;
        v_pricing_is_fallback := v_pricing_source <> 'hospital_service_pricing';
        v_pricing_row_id := CASE
            WHEN NULLIF(v_hospital_service_price, 0) IS NOT NULL THEN v_hospital_pricing_row_id
            WHEN NULLIF(v_global_service_price, 0) IS NOT NULL THEN v_global_pricing_row_id
            ELSE NULL
        END;
    END IF;

    IF GREATEST(COALESCE(p_distance_km, 0), 0) > 5 THEN
        v_distance_surcharge := (GREATEST(COALESCE(p_distance_km, 0), 0) - 5) * 2;
    END IF;
    v_total := ROUND(COALESCE(v_base_price, 0) + v_distance_surcharge, 2);

    RETURN jsonb_build_object(
        'base_cost', v_base_price,
        'distance_surcharge', v_distance_surcharge,
        'total_cost', v_total,
        'currency', 'USD',
        'pricing_service_type', v_requested_service_type,
        'pricing_resolved_service_type', v_resolved_service_type,
        'pricing_source', v_pricing_source,
        'pricing_is_fallback', v_pricing_is_fallback,
        'pricing_row_id', v_pricing_row_id
    );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;

-- The resolver is internal; normal clients use the controlled quote/create RPCs.
REVOKE EXECUTE ON FUNCTION public.resolve_emergency_pricing(TEXT, UUID, TEXT, NUMERIC)
FROM PUBLIC, anon, authenticated;

-- Patient-safe cash preflight. The client supplies only the same pricing
-- context used by request creation; finance details never cross the boundary.
CREATE OR REPLACE FUNCTION public.check_patient_cash_eligibility(
    p_service_type TEXT,
    p_hospital_id UUID,
    p_ambulance_type TEXT DEFAULT NULL,
    p_distance_km NUMERIC DEFAULT 0
)
RETURNS BOOLEAN AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_organization_id UUID;
    v_organization_active BOOLEAN;
    v_fee_percentage NUMERIC;
    v_wallet_balance NUMERIC;
    v_pricing JSONB;
    v_total_amount NUMERIC;
    v_fee_amount NUMERIC;
BEGIN
    IF NOT v_is_service_role AND auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF p_hospital_id IS NULL OR NULLIF(BTRIM(COALESCE(p_service_type, '')), '') IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT hospital.organization_id,
           organization.is_active,
           COALESCE(NULLIF(organization.ivisit_fee_percentage, 0), 2.5)
    INTO v_organization_id, v_organization_active, v_fee_percentage
    FROM public.hospitals hospital
    LEFT JOIN public.organizations organization
      ON organization.id = hospital.organization_id
    WHERE hospital.id = p_hospital_id;

    IF v_organization_id IS NULL OR COALESCE(v_organization_active, FALSE) IS NOT TRUE THEN
        RETURN FALSE;
    END IF;

    v_pricing := public.resolve_emergency_pricing(
        p_service_type => p_service_type,
        p_hospital_id => p_hospital_id,
        p_ambulance_type => p_ambulance_type,
        p_distance_km => GREATEST(COALESCE(p_distance_km, 0), 0)
    );
    v_total_amount := NULLIF(v_pricing->>'total_cost', '')::NUMERIC;

    IF v_total_amount IS NULL OR v_total_amount < 0 THEN
        RETURN FALSE;
    END IF;

    v_fee_amount := ROUND(
        v_total_amount * (COALESCE(v_fee_percentage, 2.5) / 100.0),
        2
    );

    SELECT wallet.balance
    INTO v_wallet_balance
    FROM public.organization_wallets wallet
    WHERE wallet.organization_id = v_organization_id;

    RETURN COALESCE(v_wallet_balance, 0) >= COALESCE(v_fee_amount, 0);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth;

REVOKE ALL ON FUNCTION public.check_patient_cash_eligibility(TEXT, UUID, TEXT, NUMERIC)
FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_patient_cash_eligibility(TEXT, UUID, TEXT, NUMERIC)
TO authenticated, service_role;

-- Typed bed cash preflight. Keep legacy transport callers and private finance data intact.
CREATE OR REPLACE FUNCTION public.check_patient_cash_eligibility(
    p_hospital_id UUID, p_bed_type TEXT, p_expected_total NUMERIC
)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth
AS $bed_cash$
DECLARE
    category TEXT;
    amount NUMERIC;
    rate NUMERIC;
    funds NUMERIC;
BEGIN
    IF auth.uid() IS NULL AND COALESCE(auth.role(), '') <> 'service_role' THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;
    IF p_hospital_id IS NULL OR NULLIF(BTRIM(p_bed_type), '') IS NULL
       OR p_expected_total IS NULL OR p_expected_total <= 0 THEN RETURN FALSE; END IF;

    SELECT COALESCE(NULLIF(o.ivisit_fee_percentage, 0), 2.5), COALESCE(w.balance, 0)
    INTO rate, funds FROM public.hospitals h
    JOIN public.organizations o ON o.id = h.organization_id AND o.is_active
    LEFT JOIN public.organization_wallets w ON w.organization_id = o.id
    WHERE h.id = p_hospital_id AND h.verified;
    IF NOT FOUND THEN RETURN FALSE; END IF;

    category := public.resolve_bed_request_category(p_bed_type, NULL);
    amount := (public.resolve_bed_category_quote(p_hospital_id, category)->>'total_cost')::numeric;
    IF amount IS NULL OR amount <> p_expected_total THEN RETURN FALSE; END IF;
    RETURN funds >= ROUND(amount * (rate / 100.0), 2);
EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'ROOM_PRICE_UNAVAILABLE' THEN RETURN FALSE; END IF;
    RAISE;
END;
$bed_cash$;
REVOKE ALL ON FUNCTION public.check_patient_cash_eligibility(UUID, TEXT, NUMERIC) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_patient_cash_eligibility(UUID, TEXT, NUMERIC) TO authenticated, service_role;

-- 🛠️ ATOMIC: Create Emergency with Integrated Payment (Fluid v4)
CREATE OR REPLACE FUNCTION public.create_emergency_v4(p_user_id uuid, p_request_data jsonb, p_payment_data jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_request_id UUID;
    v_display_id TEXT;
    v_visit_id TEXT;
    v_payment_id UUID;
    v_fee_amount NUMERIC;
    v_total_amount NUMERIC;
    v_pricing JSONB;
    v_fee_percentage NUMERIC := 2.5;
    v_requires_approval BOOLEAN := FALSE;
    v_awaits_payment_confirmation BOOLEAN := FALSE;
    v_requires_wallet_settlement BOOLEAN := FALSE;
    v_hospital_id UUID;
    v_organization_id UUID;
    v_patient_location GEOMETRY;
    v_transition_reason TEXT;
    v_service_type TEXT := LOWER(COALESCE(NULLIF(TRIM(COALESCE(p_request_data->>'service_type', '')), ''), ''));
    v_payment_method TEXT := LOWER(COALESCE(NULLIF(TRIM(COALESCE(p_payment_data->>'method', '')), ''), 'unknown'));
    v_payment_method_id TEXT := NULLIF(TRIM(COALESCE(p_payment_data->>'method_id', '')), '');
    v_defer_dispatch_until_payment BOOLEAN := FALSE;
    v_request_status TEXT := 'in_progress';
    v_request_payment_status TEXT := 'pending';
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'user id is required';
    END IF;

    IF v_service_type NOT IN ('ambulance', 'bed') THEN
        RAISE EXCEPTION 'Unsupported emergency service type';
    END IF;

    IF v_service_type = 'bed' THEN
        -- Validate the existing patient quantity contract before creating a request or payment.
        PERFORM public.resolve_bed_request_quantity(NULLIF(BTRIM(p_request_data->>'bed_count'), ''));
    END IF;

    IF p_payment_data IS NULL OR v_payment_method NOT IN ('cash', 'card', 'wallet') THEN
        RAISE EXCEPTION 'A supported payment method is required';
    END IF;

    v_hospital_id := NULLIF(p_request_data->>'hospital_id', '')::UUID;
    IF v_hospital_id IS NULL THEN
        RAISE EXCEPTION 'hospital_id is required';
    END IF;

    SELECT hospital.organization_id
    INTO v_organization_id
    FROM public.hospitals hospital
    JOIN public.organizations organization
      ON organization.id = hospital.organization_id
    WHERE hospital.id = v_hospital_id
      AND hospital.provider_type = 'hospital'
      AND hospital.status = 'available'
      AND hospital.emergency_eligible = true
      AND hospital.dispatch_eligible = true
      AND organization.is_active = true
      AND organization.verification_status = 'verified';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'HOSPITAL_NOT_EMERGENCY_COMMIT_ELIGIBLE';
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        IF v_actor_id IS DISTINCT FROM p_user_id THEN
            SELECT role, organization_id
            INTO v_actor_role, v_actor_org_id
            FROM public.profiles
            WHERE id = v_actor_id;

            IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
                RAISE EXCEPTION 'Unauthorized: cannot create emergency for another user';
            END IF;

            IF v_payment_method = 'wallet' THEN
                RAISE EXCEPTION 'Unauthorized: patient must confirm wallet payment';
            END IF;

            IF v_actor_role IN ('org_admin', 'dispatcher')
               AND (v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_organization_id) THEN
                RAISE EXCEPTION 'Unauthorized: emergency request outside actor organization';
            END IF;
        END IF;
    END IF;

    v_transition_reason := COALESCE(
        NULLIF(p_request_data->>'transition_reason', ''),
        NULLIF(p_request_data->>'reason', ''),
        'emergency_created'
    );

    PERFORM set_config('ivisit.transition_source', 'create_emergency_v4', true);
    PERFORM set_config('ivisit.transition_reason', v_transition_reason, true);
    PERFORM set_config('ivisit.transition_actor_id', COALESCE(v_actor_id, p_user_id)::TEXT, true);
    PERFORM set_config(
        'ivisit.transition_actor_role',
        COALESCE(
            CASE WHEN v_is_service_role THEN 'service_role' ELSE NULL END,
            NULLIF(v_actor_role, ''),
            'patient'
        ),
        true
    );
    PERFORM set_config(
        'ivisit.transition_metadata',
        jsonb_build_object(
            'service_type', v_service_type,
            'payment_method', v_payment_method
        )::TEXT,
        true
    );

    -- Payment release is server-owned. A client cannot assert a completed
    -- card, wallet, or cash settlement while creating the request.
    v_defer_dispatch_until_payment := v_payment_method = 'card';

    v_pricing := public.resolve_emergency_pricing(
        p_service_type => v_service_type,
        p_hospital_id => v_hospital_id,
        p_ambulance_type => p_request_data->>'ambulance_type',
        p_distance_km => GREATEST(
            COALESCE(NULLIF(p_request_data->>'distance_km', '')::NUMERIC, 0),
            0
        )
    );
    IF v_service_type='bed' AND nullif(btrim(p_request_data->>'bed_type'),'') IS NOT NULL THEN
      v_pricing:=public.resolve_bed_category_quote(v_hospital_id,public.resolve_bed_request_category(p_request_data->>'bed_type',p_request_data->>'specialty'));
      -- No client amount is authoritative. Reject stale cash quote before request creation.
      IF v_payment_method='cash' AND nullif(p_payment_data->>'total_amount','') IS NOT NULL AND
         abs((p_payment_data->>'total_amount')::numeric-(v_pricing->>'total_cost')::numeric) > 0.009 THEN
        RAISE EXCEPTION 'BED_PRICE_CHANGED';
      END IF;
    END IF;
    v_total_amount := NULLIF(v_pricing->>'total_cost', '')::NUMERIC;
    IF v_total_amount IS NULL OR v_total_amount < 0 THEN
        RAISE EXCEPTION 'Could not resolve canonical emergency price';
    END IF;

    SELECT COALESCE(NULLIF(organization.ivisit_fee_percentage, 0), 2.5)
    INTO v_fee_percentage
    FROM public.organizations organization
    WHERE organization.id = v_organization_id;

    v_fee_amount := ROUND(v_total_amount * (COALESCE(v_fee_percentage, 2.5) / 100.0), 2);

    IF v_payment_method = 'cash' THEN
        v_requires_approval := TRUE;
        v_request_status := 'pending_approval';
        v_request_payment_status := 'pending';
    ELSIF v_payment_method = 'card' THEN
        v_awaits_payment_confirmation := TRUE;
        v_request_status := 'pending_approval';
        v_request_payment_status := 'pending';
    ELSIF v_payment_method = 'wallet' THEN
        v_requires_wallet_settlement := TRUE;
        v_request_status := 'pending_approval';
        v_request_payment_status := 'pending';
    END IF;
    
    -- 2. Physical Location Parse
    v_patient_location := ST_SetSRID(ST_MakePoint(
        (p_request_data->'patient_location'->>'lng')::DOUBLE PRECISION,
        (p_request_data->'patient_location'->>'lat')::DOUBLE PRECISION
    ), 4326);
    
    -- 3. Create the Emergency Request
    INSERT INTO public.emergency_requests (
        user_id, hospital_id, service_type, hospital_name, specialty,
        ambulance_type, bed_number, bed_type, bed_count, patient_location, patient_snapshot, status, total_cost, payment_status
    ) VALUES (
        p_user_id, v_hospital_id, v_service_type,
        p_request_data->>'hospital_name', p_request_data->>'specialty',
        p_request_data->>'ambulance_type', p_request_data->>'bed_number', CASE WHEN v_service_type = 'bed' THEN NULLIF(BTRIM(p_request_data->>'bed_type'), '') END, CASE WHEN v_service_type = 'bed' THEN NULLIF(BTRIM(p_request_data->>'bed_count'), '') END, v_patient_location,
        p_request_data->'patient_snapshot',
        v_request_status,
        COALESCE(v_total_amount, 0),
        v_request_payment_status
    ) RETURNING id, display_id INTO v_request_id, v_display_id;

    -- 4. Create the request-derived visit in the same transaction. A request
    -- cannot report success without its canonical history row.
    INSERT INTO public.visits (
        user_id, hospital_id, request_id, status,
        date, time, type, lifecycle_state, lifecycle_updated_at
    ) VALUES (
        p_user_id,
        v_hospital_id,
        v_request_id,
        CASE v_request_status
            WHEN 'completed' THEN 'completed'
            WHEN 'cancelled' THEN 'cancelled'
            WHEN 'payment_declined' THEN 'cancelled'
            WHEN 'in_progress' THEN 'in_progress'
            WHEN 'accepted' THEN 'in_progress'
            WHEN 'arrived' THEN 'in_progress'
            ELSE 'pending'
        END,
        TO_CHAR(NOW(), 'YYYY-MM-DD'),
        TO_CHAR(NOW(), 'HH24:MI:SS'),
        'emergency',
        CASE v_request_status
            WHEN 'pending_approval' THEN 'initiated'
            WHEN 'payment_declined' THEN 'payment_declined'
            WHEN 'in_progress' THEN 'confirmed'
            WHEN 'accepted' THEN 'dispatched'
            WHEN 'arrived' THEN 'arrived'
            WHEN 'completed' THEN 'completed'
            WHEN 'cancelled' THEN 'cancelled'
            ELSE NULL
        END,
        NOW()
    ) RETURNING display_id INTO v_visit_id;

    -- 5. Process Payment Information
    INSERT INTO public.payments (
        user_id, emergency_request_id, organization_id, amount, currency,
        payment_method, status, ivisit_fee_amount, metadata
    ) VALUES (
        p_user_id, v_request_id, v_organization_id, v_total_amount,
        'USD', v_payment_method, 'pending', v_fee_amount,
        jsonb_build_object(
            'source', 'create_emergency_v4',
            'payment_kind', 'service',
            'fee_percentage', v_fee_percentage,
            'fee_amount', v_fee_amount,
            'fee', v_fee_amount,
            'method_id', v_payment_method_id,
            'client_quoted_total', NULLIF(p_payment_data->>'total_amount', '')::NUMERIC,
            'canonical_total', v_total_amount,
            'pricing_source', v_pricing->>'pricing_source',
            'pricing_is_fallback', COALESCE((v_pricing->>'pricing_is_fallback')::BOOLEAN, FALSE),
            'pricing_service_type', v_pricing->>'pricing_service_type',
            'pricing_resolved_service_type', v_pricing->>'pricing_resolved_service_type',
            'pricing_row_id', v_pricing->>'pricing_row_id',
            'defer_dispatch_until_payment', v_defer_dispatch_until_payment
        )
    ) RETURNING id INTO v_payment_id;

    UPDATE public.emergency_requests
    SET payment_id = v_payment_id,
        payment_method_id = v_payment_method_id,
        total_cost = v_total_amount,
        updated_at = NOW()
    WHERE id = v_request_id;

    IF v_payment_method = 'cash' THEN
        PERFORM public.notify_cash_approval_org_admins_internal(
            v_request_id,
            v_payment_id,
            v_total_amount,
            v_fee_amount,
            NULL,
            NULL,
            NULL,
            v_organization_id
        );
    END IF;

    RETURN jsonb_build_object(
        'success', TRUE,
        'request_id', v_request_id,
        'display_id', v_display_id,
        'visit_id', v_visit_id,
        'payment_id', v_payment_id,
        'requires_approval', v_requires_approval,
        'awaits_payment_confirmation', v_awaits_payment_confirmation,
        'requires_wallet_settlement', v_requires_wallet_settlement,
        'payment_status', v_request_payment_status,
        'emergency_status', v_request_status,
        'canonical_total', v_total_amount,
        'pricing', v_pricing,
        'pricing_source', v_pricing->>'pricing_source',
        'pricing_is_fallback', COALESCE((v_pricing->>'pricing_is_fallback')::BOOLEAN, FALSE),
        'currency', 'USD'
    );
END;
$function$;

-- 🛠️ Stripe webhook finalize card payment after confirmation
-- BEGIN EMERGENCY_PAYMENT_RELEASE_GATE
-- This projection is the only payment predicate dispatch commands consume.
-- It requires the request-linked payment and method-specific backend evidence.
CREATE OR REPLACE FUNCTION public.emergency_dispatch_payment_snapshot(
    p_request_id UUID
)
RETURNS JSONB AS $$
DECLARE
    v_request public.emergency_requests%ROWTYPE;
    v_payment public.payments%ROWTYPE;
    v_method_proven BOOLEAN := FALSE;
    v_reasons JSONB := '[]'::JSONB;
BEGIN
    SELECT request.*
    INTO v_request
    FROM public.emergency_requests request
    WHERE request.id = p_request_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'ready', false,
            'request_id', p_request_id,
            'reasons', jsonb_build_array('request_not_found')
        );
    END IF;

    IF v_request.payment_id IS NOT NULL THEN
        SELECT payment.*
        INTO v_payment
        FROM public.payments payment
        WHERE payment.id = v_request.payment_id
          AND payment.emergency_request_id = v_request.id;
    END IF;

    IF v_payment.id IS NOT NULL THEN
        v_method_proven := CASE v_payment.payment_method
            WHEN 'card' THEN
                v_payment.stripe_payment_intent_id IS NOT NULL
                AND v_payment.metadata->>'source' = 'complete_card_payment'
            WHEN 'wallet' THEN
                v_payment.metadata->>'source' = 'process_wallet_payment'
                AND EXISTS (
                    SELECT 1
                    FROM public.wallet_ledger ledger
                    WHERE ledger.reference_id = v_payment.id
                      AND ledger.idempotency_key = 'payment:' || v_payment.id::TEXT || ':patient_wallet_debit'
                      AND ledger.transaction_type = 'debit'
                      AND ledger.amount = -v_payment.amount
                )
            WHEN 'cash' THEN
                v_payment.metadata->>'source' = 'approve_cash_payment'
                OR (
                    v_payment.metadata->>'source' = 'approve_demo_cash_payment'
                    AND COALESCE((v_payment.metadata->>'demo')::BOOLEAN, FALSE)
                    AND v_payment.metadata->>'settlement' = 'simulated'
                )
            ELSE false
        END;
    END IF;

    IF v_request.status <> 'in_progress' THEN
        v_reasons := v_reasons || jsonb_build_array('request_not_released');
    END IF;
    IF v_request.payment_id IS NULL OR v_payment.id IS NULL THEN
        v_reasons := v_reasons || jsonb_build_array('linked_payment_missing');
    END IF;
    IF COALESCE(v_request.payment_status, 'pending') NOT IN ('paid', 'completed') THEN
        v_reasons := v_reasons || jsonb_build_array('request_payment_pending');
    END IF;
    IF COALESCE(v_payment.status, 'pending') <> 'completed' THEN
        v_reasons := v_reasons || jsonb_build_array('payment_not_completed');
    END IF;
    IF v_payment.id IS NOT NULL AND NOT v_method_proven THEN
        v_reasons := v_reasons || jsonb_build_array('settlement_proof_missing');
    END IF;

    RETURN jsonb_build_object(
        'ready', jsonb_array_length(v_reasons) = 0,
        'request_id', p_request_id,
        'payment_id', v_payment.id,
        'payment_method', v_payment.payment_method,
        'payment_status', v_payment.status,
        'request_payment_status', v_request.payment_status,
        'method_proven', v_method_proven,
        'reasons', v_reasons
    );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.emergency_dispatch_payment_snapshot(UUID)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.emergency_dispatch_payment_snapshot(UUID)
    TO service_role;
-- END EMERGENCY_PAYMENT_RELEASE_GATE

CREATE OR REPLACE FUNCTION public.complete_card_payment(p_payment_intent_id text, p_provider_response jsonb DEFAULT '{}'::jsonb, p_fee_amount numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_payment RECORD;
    v_request_status TEXT := NULL;
    v_request_payment_status TEXT := NULL;
    v_request_payment_id UUID := NULL; v_request_hold TEXT := NULL; v_request_service TEXT := NULL;
    v_effective_fee_amount NUMERIC := 0;
BEGIN
    IF NOT v_is_service_role THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF NULLIF(TRIM(COALESCE(p_payment_intent_id, '')), '') IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'payment intent id is required');
    END IF;

    SELECT p.*
    INTO v_payment
    FROM public.payments p
    WHERE p.stripe_payment_intent_id = p_payment_intent_id
    FOR UPDATE;

    IF v_payment.id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Card payment not found');
    END IF;

    IF COALESCE(v_payment.payment_method, '') <> 'card' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment is not a card payment');
    END IF;

    IF v_payment.emergency_request_id IS NOT NULL THEN
        SELECT request.status, request.payment_status, request.payment_id, request.card_bed_hold_intent_id, request.service_type
        INTO v_request_status, v_request_payment_status, v_request_payment_id, v_request_hold, v_request_service
        FROM public.emergency_requests request
        WHERE request.id = v_payment.emergency_request_id
        FOR UPDATE;

        IF NOT FOUND OR v_request_payment_id IS DISTINCT FROM v_payment.id THEN
            RETURN jsonb_build_object('success', false, 'error', 'Card payment is not linked to its emergency request');
        END IF;
    END IF;

    IF COALESCE(v_payment.status, '') = 'completed'
       AND (
            v_payment.emergency_request_id IS NULL
            OR COALESCE(v_request_payment_status, 'completed') = 'completed'
       ) THEN
        RETURN jsonb_build_object(
            'success', true,
            'payment_id', v_payment.id,
            'request_id', v_payment.emergency_request_id,
            'already_completed', true
        );
    END IF;

    IF v_payment.status = 'refunded' THEN
        RETURN jsonb_build_object('success',true,'already_refunded',true,'payment_id',v_payment.id);
    END IF;
    IF v_request_service='bed' THEN
        IF v_request_hold IS DISTINCT FROM p_payment_intent_id THEN
            RETURN jsonb_build_object('success',false,'error','BED_CARD_HOLD_REQUIRED');
        END IF;
        IF p_provider_response->>'id' IS DISTINCT FROM p_payment_intent_id
           OR p_provider_response->>'status' IS DISTINCT FROM 'succeeded'
           OR p_provider_response->>'amount_received' IS DISTINCT FROM round(v_payment.amount*100)::bigint::text
           OR lower(p_provider_response->>'currency') IS DISTINCT FROM lower(v_payment.currency)
           OR p_provider_response->'metadata'->>'payment_id' IS DISTINCT FROM v_payment.id::text
           OR p_provider_response->'metadata'->>'emergency_request_id' IS DISTINCT FROM v_payment.emergency_request_id::text
           OR p_provider_response->'metadata'->>'user_id' IS DISTINCT FROM v_payment.user_id::text
           OR p_provider_response->'metadata'->>'organization_id' IS DISTINCT FROM v_payment.organization_id::text THEN
            RETURN jsonb_build_object('success',false,'error','BED_CARD_PROVIDER_PROOF_REQUIRED');
        END IF;
        IF v_request_status IN ('cancelled','payment_declined') THEN
            RETURN jsonb_build_object('success',false,'requires_refund',true,'payment_id',v_payment.id,'request_id',v_payment.emergency_request_id);
        END IF;
    END IF;
    v_effective_fee_amount := COALESCE(
        p_fee_amount,
        NULLIF(v_payment.ivisit_fee_amount, 0),
        NULLIF((v_payment.metadata->>'fee_amount')::NUMERIC, 0),
        NULLIF((v_payment.metadata->>'fee')::NUMERIC, 0),
        0
    );

    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'stripe_webhook', true);
    PERFORM set_config('ivisit.transition_reason', 'card_payment_confirmed', true);
    PERFORM set_config(
        'ivisit.transition_metadata',
        jsonb_build_object(
            'payment_intent_id', p_payment_intent_id,
            'payment_id', v_payment.id
        )::TEXT,
        true
    );
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    UPDATE public.payments
    SET status = 'completed',
        processed_at = COALESCE(processed_at, NOW()),
        ivisit_fee_amount = v_effective_fee_amount,
        metadata = COALESCE(metadata, '{}'::JSONB) || jsonb_build_object(
            'fee_amount', v_effective_fee_amount,
            'fee', v_effective_fee_amount,
            'source', 'complete_card_payment'
        ),
        provider_response = COALESCE(p_provider_response, provider_response, '{}'::JSONB),
        updated_at = NOW()
    WHERE id = v_payment.id;

    IF v_payment.emergency_request_id IS NOT NULL THEN
        IF COALESCE(v_request_status, 'pending_approval') NOT IN ('completed', 'cancelled', 'payment_declined') THEN
            UPDATE public.emergency_requests
            SET status = CASE
                    WHEN status = 'pending_approval' THEN 'in_progress'
                    ELSE status
                END,
                payment_status = 'completed',
                card_bed_hold_intent_id = NULL, card_bed_hold_expires_at = NULL,
                updated_at = NOW()
            WHERE id = v_payment.emergency_request_id
            RETURNING status INTO v_request_status;

        END IF;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', v_payment.id,
        'request_id', v_payment.emergency_request_id,
        'request_status', v_request_status,
        'fee_amount', v_effective_fee_amount
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_available_ambulances(UUID, INTEGER, TEXT)
    FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_available_ambulances(UUID, INTEGER, TEXT)
    TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_ambulance_status(UUID, TEXT, JSONB, TIMESTAMPTZ, UUID)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_ambulance_status(UUID, TEXT, JSONB, TIMESTAMPTZ, UUID)
    TO service_role;

-- 🛠️ Stripe webhook fail card payment and close the pending request safely
CREATE OR REPLACE FUNCTION public.fail_card_payment(
    p_payment_intent_id TEXT,
    p_provider_response JSONB DEFAULT '{}'::JSONB,
    p_failure_reason TEXT DEFAULT NULL
) RETURNS JSONB AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_payment RECORD;
    v_request_status TEXT := NULL;
    v_request_payment_status TEXT := NULL;
    v_request_payment_id UUID := NULL;
BEGIN
    IF NOT v_is_service_role THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF NULLIF(TRIM(COALESCE(p_payment_intent_id, '')), '') IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'payment intent id is required');
    END IF;

    SELECT p.*
    INTO v_payment
    FROM public.payments p
    WHERE p.stripe_payment_intent_id = p_payment_intent_id
    FOR UPDATE;

    IF v_payment.id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Card payment not found');
    END IF;

    IF COALESCE(v_payment.payment_method, '') <> 'card' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment is not a card payment');
    END IF;

    IF v_payment.emergency_request_id IS NOT NULL THEN
        SELECT request.status, request.payment_status, request.payment_id
        INTO v_request_status, v_request_payment_status, v_request_payment_id
        FROM public.emergency_requests request
        WHERE request.id = v_payment.emergency_request_id
        FOR UPDATE;

        IF NOT FOUND OR v_request_payment_id IS DISTINCT FROM v_payment.id THEN
            RETURN jsonb_build_object('success', false, 'error', 'Card payment is not linked to its emergency request');
        END IF;
    END IF;

    IF COALESCE(v_payment.status, '') IN ('completed','refunded') THEN
        RETURN jsonb_build_object(
            'success', true,
            'payment_id', v_payment.id,
            'request_id', v_payment.emergency_request_id,
            'ignored_after_success', true
        );
    END IF;

    IF COALESCE(v_payment.status, '') IN ('failed', 'declined')
       AND (
            v_payment.emergency_request_id IS NULL
            OR COALESCE(v_request_status, 'payment_declined') = 'payment_declined'
       ) THEN
        RETURN jsonb_build_object(
            'success', true,
            'payment_id', v_payment.id,
            'request_id', v_payment.emergency_request_id,
            'already_failed', true
        );
    END IF;

    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'stripe_webhook', true);
    PERFORM set_config(
        'ivisit.transition_reason',
        COALESCE(NULLIF(TRIM(p_failure_reason), ''), 'card_payment_failed'),
        true
    );
    PERFORM set_config(
        'ivisit.transition_metadata',
        jsonb_build_object(
            'payment_intent_id', p_payment_intent_id,
            'payment_id', v_payment.id
        )::TEXT,
        true
    );
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    UPDATE public.payments
    SET status = 'failed',
        processed_at = COALESCE(processed_at, NOW()),
        metadata = COALESCE(metadata, '{}'::JSONB) || jsonb_build_object(
            'failure_reason', COALESCE(NULLIF(TRIM(p_failure_reason), ''), 'card_payment_failed'),
            'source', 'fail_card_payment'
        ),
        provider_response = COALESCE(p_provider_response, provider_response, '{}'::JSONB),
        updated_at = NOW()
    WHERE id = v_payment.id;

    IF v_payment.emergency_request_id IS NOT NULL
       AND COALESCE(v_request_status, 'pending_approval') NOT IN ('completed', 'cancelled', 'payment_declined') THEN
        UPDATE public.emergency_requests
        SET status = 'payment_declined',
            payment_status = 'failed',
            updated_at = NOW()
        WHERE id = v_payment.emergency_request_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', v_payment.id,
        'request_id', v_payment.emergency_request_id
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 🛠️ ATOMIC: Approve Cash Payment
CREATE OR REPLACE FUNCTION public.approve_cash_payment(p_payment_id uuid, p_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_payment RECORD;
    v_request_org_id UUID;
    v_request_status TEXT;
    v_request_payment_status TEXT;
    v_request_service_type TEXT;
    v_org_wallet_id UUID;
    v_org_balance NUMERIC;
    v_platform_wallet_id UUID;
    v_org_ledger_id UUID;
    v_platform_ledger_id UUID;
    v_fee_amount NUMERIC;
    v_fee_percentage NUMERIC;
    v_assigned_ambulance_id UUID;
    v_responder_name TEXT;
    v_responder_phone TEXT;
    v_responder_vehicle_type TEXT;
    v_responder_vehicle_plate TEXT;
BEGIN
    SELECT
        p.*,
        NULLIF((p.metadata->>'fee_amount')::NUMERIC, 0) AS calculated_fee,
        NULLIF((p.metadata->>'fee')::NUMERIC, 0) AS legacy_calculated_fee
    INTO v_payment
    FROM public.payments p
    WHERE p.id = p_payment_id
      AND p.emergency_request_id = p_request_id
    FOR UPDATE;

    IF v_payment.id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment/request pair not found');
    END IF;

    IF COALESCE(v_payment.payment_method, '') <> 'cash' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment is not a cash payment');
    END IF;

    SELECT er.service_type, h.organization_id, er.status, er.payment_status
    INTO v_request_service_type, v_request_org_id, v_request_status, v_request_payment_status
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = p_request_id
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Emergency request not found');
    END IF;

    v_request_status := public.canonicalize_emergency_status(v_request_status, v_request_status);

    IF v_payment.organization_id IS DISTINCT FROM v_request_org_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment/request organization mismatch');
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for cash approval';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    IF COALESCE(v_payment.status, '') = 'completed'
       AND COALESCE(v_request_payment_status, '') IN ('paid', 'completed') THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_completed', true,
            'payment_id', p_payment_id,
            'request_id', p_request_id,
            'request_status', v_request_status
        );
    END IF;

    IF COALESCE(v_payment.status, '') <> 'pending' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Cash payment is not pending approval',
            'payment_status', v_payment.status
        );
    END IF;

    IF v_request_status <> 'pending_approval' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Request is not awaiting cash approval',
            'request_status', v_request_status
        );
    END IF;

    IF COALESCE(v_request_payment_status, 'pending') NOT IN ('pending', 'requires_approval') THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Request payment is not in a pending approval state',
            'payment_status', v_request_payment_status
        );
    END IF;

    IF NOT public.is_valid_emergency_status_transition(v_request_status, 'in_progress') THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Illegal emergency status transition',
            'from_status', v_request_status,
            'to_status', 'in_progress'
        );
    END IF;

    PERFORM public.set_emergency_transition_context(
        p_source => 'approve_cash_payment',
        p_reason => 'cash_payment_approved',
        p_actor_id => v_actor_id,
        p_actor_role => CASE
            WHEN v_is_service_role THEN 'service_role'
            ELSE COALESCE(v_actor_role, 'unknown')
        END,
        p_metadata => jsonb_build_object(
            'payment_id', p_payment_id,
            'request_id', p_request_id,
            'previous_status', v_request_status,
            'service_type', v_request_service_type
        ),
        p_allow_status_write => true
    );

    SELECT id, balance INTO v_org_wallet_id, v_org_balance
    FROM public.organization_wallets
    WHERE organization_id = v_payment.organization_id
    FOR UPDATE;

    IF v_org_wallet_id IS NULL AND v_payment.organization_id IS NOT NULL THEN
        INSERT INTO public.organization_wallets (organization_id, balance)
        VALUES (v_payment.organization_id, 0)
        RETURNING id, balance INTO v_org_wallet_id, v_org_balance;
    END IF;

    SELECT id INTO v_platform_wallet_id FROM public.ivisit_main_wallet LIMIT 1 FOR UPDATE;

    IF v_platform_wallet_id IS NULL THEN
        INSERT INTO public.ivisit_main_wallet (balance, currency, last_updated)
        VALUES (0, COALESCE(NULLIF(v_payment.currency, ''), 'USD'), NOW())
        RETURNING id INTO v_platform_wallet_id;
    END IF;

    SELECT ivisit_fee_percentage
    INTO v_fee_percentage
    FROM public.organizations
    WHERE id = v_request_org_id;

    v_fee_amount := COALESCE(
        NULLIF(v_payment.ivisit_fee_amount, 0),
        v_payment.calculated_fee,
        v_payment.legacy_calculated_fee,
        ROUND(COALESCE(v_payment.amount, 0) * (COALESCE(v_fee_percentage, 2.5) / 100.0), 2),
        0
    );

    IF v_fee_amount > 0 THEN
        IF v_org_balance < v_fee_amount THEN
            RETURN jsonb_build_object('success', false, 'error', 'Organization balance insufficient for platform fee');
        END IF;

        INSERT INTO public.wallet_ledger (
            wallet_id, amount, transaction_type, description, reference_id,
            idempotency_key, metadata
        ) VALUES (
            v_org_wallet_id, -v_fee_amount, 'debit',
            'iVisit Platform Fee (Cash Payment)', p_payment_id,
            'payment:' || p_payment_id::TEXT || ':cash_org_fee_debit',
            jsonb_build_object('source', 'approve_cash_payment')
        )
        ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING
        RETURNING id INTO v_org_ledger_id;

        INSERT INTO public.wallet_ledger (
            wallet_id, amount, transaction_type, description, reference_id,
            idempotency_key, metadata
        ) VALUES (
            v_platform_wallet_id, v_fee_amount, 'credit',
            'Platform Fee (Cash Payment)', p_payment_id,
            'payment:' || p_payment_id::TEXT || ':cash_platform_fee_credit',
            jsonb_build_object('source', 'approve_cash_payment')
        )
        ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING
        RETURNING id INTO v_platform_ledger_id;

        IF v_org_ledger_id IS NULL OR v_platform_ledger_id IS NULL THEN
            RAISE EXCEPTION 'Cash settlement retry state is inconsistent';
        END IF;

        UPDATE public.organization_wallets
        SET balance = balance - v_fee_amount,
            updated_at = NOW()
        WHERE id = v_org_wallet_id;

        UPDATE public.ivisit_main_wallet
        SET balance = balance + v_fee_amount,
            last_updated = NOW()
        WHERE id = v_platform_wallet_id;
    END IF;

    UPDATE public.payments
    SET status = 'completed',
        processed_at = NOW(),
        ivisit_fee_amount = v_fee_amount,
        metadata = COALESCE(metadata, '{}'::jsonb) || jsonb_build_object(
            'source', 'approve_cash_payment',
            'fee_amount', v_fee_amount,
            'fee', v_fee_amount
        ),
        updated_at = NOW()
    WHERE id = p_payment_id;

    UPDATE public.emergency_requests
    SET status = 'in_progress',
        payment_status = 'completed',
        updated_at = NOW()
    WHERE id = p_request_id;

    IF v_request_service_type = 'ambulance'
       AND EXISTS (
            SELECT 1
            FROM public.emergency_requests request
            WHERE request.id = p_request_id
              AND request.status IN ('accepted', 'arrived')
       ) THEN
        UPDATE public.emergency_requests er
        SET responder_id = COALESCE(er.responder_id, a.profile_id),
            responder_name = COALESCE(
                NULLIF(BTRIM(er.responder_name), ''),
                NULLIF(BTRIM(p.full_name), ''),
                NULLIF(BTRIM(a.call_sign), ''),
                NULLIF(BTRIM(a.vehicle_number), ''),
                NULLIF(BTRIM(a.type), ''),
                'Responder'
            ),
            responder_phone = COALESCE(
                NULLIF(BTRIM(er.responder_phone), ''),
                NULLIF(BTRIM(p.phone), '')
            ),
            responder_vehicle_type = COALESCE(
                NULLIF(BTRIM(er.responder_vehicle_type), ''),
                NULLIF(BTRIM(a.type), '')
            ),
            responder_vehicle_plate = COALESCE(
                NULLIF(BTRIM(er.responder_vehicle_plate), ''),
                NULLIF(BTRIM(a.license_plate), ''),
                NULLIF(BTRIM(a.vehicle_number), '')
            ),
            updated_at = NOW()
        FROM public.ambulances a
        LEFT JOIN public.profiles p ON p.id = a.profile_id
        WHERE er.id = p_request_id
          AND er.ambulance_id = a.id;
    END IF;

    SELECT ambulance_id, responder_name, responder_phone, responder_vehicle_type, responder_vehicle_plate
    INTO v_assigned_ambulance_id, v_responder_name, v_responder_phone, v_responder_vehicle_type, v_responder_vehicle_plate
    FROM public.emergency_requests
    WHERE id = p_request_id;

    RETURN jsonb_build_object(
        'success', true,
        'fee_deducted', v_fee_amount,
        'new_balance', COALESCE((v_org_balance - v_fee_amount), 0),
        'ambulance_id', v_assigned_ambulance_id,
        'responder_name', v_responder_name,
        'responder_phone', v_responder_phone,
        'responder_vehicle_type', v_responder_vehicle_type,
        'responder_vehicle_plate', v_responder_vehicle_plate
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_emergency_v4(UUID, JSONB, JSONB) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.complete_card_payment(TEXT, JSONB, NUMERIC) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fail_card_payment(TEXT, JSONB, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.approve_cash_payment(UUID, UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.decline_cash_payment(UUID, UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.process_cash_payment_v2(UUID, UUID, NUMERIC, TEXT) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.create_emergency_v4(UUID, JSONB, JSONB) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.complete_card_payment(TEXT, JSONB, NUMERIC) TO service_role;
GRANT EXECUTE ON FUNCTION public.fail_card_payment(TEXT, JSONB, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.approve_cash_payment(UUID, UUID) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.decline_cash_payment(UUID, UUID) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.process_cash_payment_v2(UUID, UUID, NUMERIC, TEXT) TO authenticated, service_role;

-- 🛠️ ATOMIC: Decline Cash Payment
CREATE OR REPLACE FUNCTION public.decline_cash_payment(
    p_payment_id UUID,
    p_request_id UUID
) RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_payment RECORD;
    v_request_org_id UUID;
    v_request_status TEXT;
    v_request_payment_status TEXT;
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'decline_cash_payment', true);
    PERFORM set_config('ivisit.transition_reason', 'cash_payment_declined', true);
    PERFORM set_config(
        'ivisit.transition_metadata',
        jsonb_build_object('payment_id', p_payment_id, 'request_id', p_request_id)::TEXT,
        true
    );
    IF v_actor_id IS NOT NULL THEN
        PERFORM set_config('ivisit.transition_actor_id', v_actor_id::TEXT, true);
    END IF;
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    SELECT p.*
    INTO v_payment
    FROM public.payments p
    WHERE p.id = p_payment_id
      AND p.status = 'pending'
      AND p.emergency_request_id = p_request_id
    FOR UPDATE;

    IF v_payment.id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Pending payment/request pair not found');
    END IF;

    IF COALESCE(v_payment.payment_method, '') <> 'cash' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment is not a cash payment');
    END IF;

    SELECT h.organization_id, er.status, er.payment_status
    INTO v_request_org_id, v_request_status, v_request_payment_status
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = p_request_id
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Emergency request not found');
    END IF;

    IF v_payment.organization_id IS DISTINCT FROM v_request_org_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'Payment/request organization mismatch');
    END IF;

    IF v_request_status NOT IN ('pending_approval', 'pending') THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Request is not awaiting cash approval',
            'request_status', v_request_status
        );
    END IF;

    IF COALESCE(v_request_payment_status, 'pending') NOT IN ('pending', 'requires_approval') THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Request payment is not in a pending approval state',
            'payment_status', v_request_payment_status
        );
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for cash decline';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    UPDATE public.payments SET status = 'failed', updated_at = NOW() WHERE id = p_payment_id;
    UPDATE public.emergency_requests
    SET status = 'payment_declined', payment_status = 'failed', updated_at = NOW()
    WHERE id = p_request_id;
    RETURN jsonb_build_object('success', TRUE, 'status', 'declined');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 🛠️ ATOMIC: Process Manual Cash Payment (Fluid v2)
-- Used by Console admins to record offline payments
CREATE OR REPLACE FUNCTION public.process_cash_payment_v2(
    p_emergency_request_id UUID,
    p_organization_id UUID,
    p_amount NUMERIC,
    p_currency TEXT DEFAULT 'USD'
) RETURNS JSONB AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_user_id UUID;
    v_request_org_id UUID;
    v_request_status TEXT;
    v_fee_amount NUMERIC;
    v_fee_percentage NUMERIC;
    v_payment_id UUID;
BEGIN
    -- 1. Validate actor scope for a mutation RPC
    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for cash processing';
        END IF;
    END IF;

    -- 2. Validate request scope + lock target row
    SELECT er.user_id, h.organization_id, er.status
    INTO v_user_id, v_request_org_id, v_request_status
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = p_emergency_request_id
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Emergency request not found');
    END IF;

    IF v_request_org_id IS DISTINCT FROM p_organization_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'Request/organization mismatch');
    END IF;

    IF NOT v_is_service_role AND v_actor_role IN ('org_admin', 'dispatcher') THEN
        IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM p_organization_id THEN
            RAISE EXCEPTION 'Unauthorized: request outside actor organization';
        END IF;
    END IF;

    IF v_request_status IN ('cancelled', 'completed') THEN
        RETURN jsonb_build_object('success', false, 'error', 'Request is not eligible for manual cash processing');
    END IF;

    -- 3. Get Fee Config
    SELECT ivisit_fee_percentage INTO v_fee_percentage FROM public.organizations WHERE id = p_organization_id;
    
    v_fee_amount := p_amount * (COALESCE(v_fee_percentage, 2.5) / 100);

    -- 4. Create Completed Payment
    INSERT INTO public.payments (
        user_id, 
        emergency_request_id, 
        organization_id, 
        amount, 
        currency, 
        payment_method, 
        status, 
        ivisit_fee_amount,
        processed_at
    )
    VALUES (
        v_user_id, 
        p_emergency_request_id, 
        p_organization_id, 
        p_amount, 
        p_currency, 
        'cash', 
        'completed', 
        v_fee_amount,
        NOW()
    )
    RETURNING id INTO v_payment_id;

    UPDATE public.emergency_requests
    SET payment_status = 'completed',
        updated_at = NOW()
    WHERE id = p_emergency_request_id;

    RETURN jsonb_build_object(
        'success', true, 
        'payment_id', v_payment_id, 
        'fee_calculated', v_fee_amount
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 🏯 Module 10: Legacy Logistics Logic
-- Reintroducing critical driver & bed management RPCs

-- 1. Bed Management
CREATE OR REPLACE FUNCTION public.discharge_patient(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'discharge_patient', true);
    PERFORM set_config('ivisit.transition_reason', 'patient_discharged', true);
    IF v_actor_id IS NOT NULL THEN
        PERFORM set_config('ivisit.transition_actor_id', v_actor_id::TEXT, true);
    END IF;
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    SELECT h.organization_id
    INTO v_request_org_id
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = request_uuid::UUID
      AND er.service_type = 'bed'
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for bed discharge';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    UPDATE public.emergency_requests
    SET status = 'completed', updated_at = NOW()
    WHERE id = request_uuid::UUID AND service_type = 'bed';
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE FUNCTION public.cancel_bed_reservation(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'cancel_bed_reservation', true);
    PERFORM set_config('ivisit.transition_reason', 'bed_reservation_cancelled', true);
    IF v_actor_id IS NOT NULL THEN
        PERFORM set_config('ivisit.transition_actor_id', v_actor_id::TEXT, true);
    END IF;
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    SELECT h.organization_id
    INTO v_request_org_id
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = request_uuid::UUID
      AND er.service_type = 'bed'
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for bed cancel';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    UPDATE public.emergency_requests
    SET status = 'cancelled', updated_at = NOW()
    WHERE id = request_uuid::UUID AND service_type = 'bed';
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 2. Driver Management
CREATE OR REPLACE FUNCTION public.complete_trip(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'complete_trip', true);
    PERFORM set_config('ivisit.transition_reason', 'trip_completed', true);
    IF v_actor_id IS NOT NULL THEN
        PERFORM set_config('ivisit.transition_actor_id', v_actor_id::TEXT, true);
    END IF;
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    SELECT h.organization_id
    INTO v_request_org_id
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = request_uuid::UUID
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for trip completion';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    UPDATE public.emergency_requests
    SET status = 'completed', updated_at = NOW()
    WHERE id = request_uuid::UUID;
    -- Note: Amb status trigger separates concerns
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE FUNCTION public.cancel_trip(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'cancel_trip', true);
    PERFORM set_config('ivisit.transition_reason', 'trip_cancelled', true);
    IF v_actor_id IS NOT NULL THEN
        PERFORM set_config('ivisit.transition_actor_id', v_actor_id::TEXT, true);
    END IF;
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    SELECT h.organization_id
    INTO v_request_org_id
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = request_uuid::UUID
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for trip cancellation';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    UPDATE public.emergency_requests
    SET status = 'cancelled', updated_at = NOW()
    WHERE id = request_uuid::UUID;
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 3. Availability Management
CREATE OR REPLACE FUNCTION public.update_hospital_availability(hospital_id uuid, beds_available integer, er_wait_time integer, p_status text, ambulance_count integer)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actor_id UUID := auth.uid(); v_h public.hospitals%ROWTYPE; v_b jsonb;
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_hospital_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    SELECT organization_id
    INTO v_hospital_org_id
    FROM public.hospitals h
    WHERE h.id = hospital_id
    FOR UPDATE OF h;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for hospital availability update';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_hospital_org_id THEN
                RAISE EXCEPTION 'Unauthorized: hospital outside actor organization';
            END IF;
        END IF;
    END IF;


 SELECT * INTO v_h FROM public.hospitals h WHERE h.id=hospital_id FOR UPDATE;
 IF beds_available IS NOT NULL THEN
  v_b:=public.adjust_hospital_bed_availability(v_h.available_beds,v_h.icu_beds_available,v_h.total_beds,v_h.bed_availability,beds_available,NULL,NULL);
 END IF;
 UPDATE public.hospitals h SET
   available_beds=coalesce((v_b->>'available_beds')::integer,h.available_beds),
   icu_beds_available=coalesce((v_b->>'icu_beds_available')::integer,h.icu_beds_available),
   total_beds=coalesce((v_b->>'total_beds')::integer,h.total_beds),
   bed_availability=coalesce(v_b->'bed_availability',h.bed_availability),
   emergency_wait_time_minutes=coalesce(er_wait_time,h.emergency_wait_time_minutes),
   wait_time=CASE WHEN er_wait_time IS NULL THEN h.wait_time ELSE er_wait_time||' mins' END,
   status=coalesce(nullif(btrim(p_status),''),h.status),
   ambulances_count=coalesce(ambulance_count,h.ambulances_count),
   last_availability_update=CASE WHEN v_b IS NOT NULL THEN now() ELSE h.last_availability_update END,
   updated_at=now()
 WHERE h.id=hospital_id;
     RETURN FOUND;
END;
$function$
;



-- 🏯 Module 11: Pricing System
-- Standardized pricing for services and rooms

-- 1. Service Pricing Table
CREATE TABLE IF NOT EXISTS public.service_pricing (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    hospital_id UUID REFERENCES public.hospitals(id) ON DELETE CASCADE,
    service_type TEXT NOT NULL,
    service_name TEXT NOT NULL,
    base_price NUMERIC NOT NULL DEFAULT 0,
    description TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE(hospital_id, service_type)
);

-- 2. Room Pricing Table
CREATE TABLE IF NOT EXISTS public.room_pricing (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    hospital_id UUID REFERENCES public.hospitals(id) ON DELETE CASCADE,
    room_type TEXT NOT NULL,
    room_name TEXT NOT NULL,
    price_per_night NUMERIC NOT NULL DEFAULT 0,
    description TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE(hospital_id, room_type)
);

-- 3. RLS
ALTER TABLE public.service_pricing ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.room_pricing ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Public view active service pricing" ON public.service_pricing FOR SELECT USING (true);
CREATE POLICY "Public view active room pricing" ON public.room_pricing FOR SELECT USING (true);

-- Allow Org Admins to manage own hospital pricing
CREATE POLICY "Org Admins manage pricing" ON public.service_pricing FOR ALL
USING (
    hospital_id IN (SELECT id FROM public.hospitals WHERE organization_id = public.p_get_current_org_id())
    OR public.p_is_admin()
);

CREATE POLICY "Org Admins manage room pricing" ON public.room_pricing FOR ALL
USING (
    hospital_id IN (SELECT id FROM public.hospitals WHERE organization_id = public.p_get_current_org_id())
    OR public.p_is_admin()
);

-- 4. RPCs
CREATE OR REPLACE FUNCTION public.upsert_service_pricing(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_hospital_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_hospital_id UUID;
    v_service_type TEXT;
    v_base_price NUMERIC;
BEGIN
    v_hospital_id := (payload->>'hospital_id')::UUID;
    v_service_type := payload->>'service_type';
    v_base_price := (payload->>'base_price')::NUMERIC;

    IF v_hospital_id IS NOT NULL THEN
        SELECT organization_id
        INTO v_hospital_org_id
        FROM public.hospitals
        WHERE id = v_hospital_id;

        IF v_hospital_org_id IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'Hospital not found');
        END IF;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for pricing update';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_hospital_id IS NULL THEN
                RAISE EXCEPTION 'Unauthorized: global pricing mutations require admin role';
            END IF;

            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_hospital_org_id THEN
                RAISE EXCEPTION 'Unauthorized: hospital outside actor organization';
            END IF;
        END IF;
    END IF;
    
    INSERT INTO public.service_pricing (hospital_id, service_type, service_name, base_price, description)
    VALUES (
        v_hospital_id,
        v_service_type,
        payload->>'service_name',
        v_base_price,
        payload->>'description'
    )
    ON CONFLICT (hospital_id, service_type)
    DO UPDATE SET
        service_name = EXCLUDED.service_name,
        base_price = EXCLUDED.base_price,
        description = EXCLUDED.description,
        updated_at = NOW();
        
    RETURN jsonb_build_object('success', true);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.upsert_room_pricing(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_hospital_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_hospital_id UUID;
    v_room_type TEXT;
    v_price NUMERIC;
BEGIN
    v_hospital_id := (payload->>'hospital_id')::UUID;
    v_room_type := public.normalize_bed_category_key(payload->>'room_type');
    v_price := (payload->>'price_per_night')::NUMERIC;
    IF nullif(v_room_type,'') IS NULL OR v_price IS NULL OR v_price<0 THEN RAISE EXCEPTION 'INVALID_ROOM_PRICING'; END IF;

    IF v_hospital_id IS NOT NULL THEN
        SELECT organization_id
        INTO v_hospital_org_id
        FROM public.hospitals
        WHERE id = v_hospital_id;

        IF v_hospital_org_id IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'Hospital not found');
        END IF;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for pricing update';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_hospital_id IS NULL THEN
                RAISE EXCEPTION 'Unauthorized: global pricing mutations require admin role';
            END IF;

            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_hospital_org_id THEN
                RAISE EXCEPTION 'Unauthorized: hospital outside actor organization';
            END IF;
        END IF;
    END IF;
    
    -- Lock one normalized hospital/category key. Existing alias rows are kept
    -- and synchronized rather than silently deleting historical records.
    PERFORM pg_advisory_xact_lock(hashtextextended('bed-price:'||coalesce(v_hospital_id::text,'global')||':'||v_room_type,0));
    IF v_hospital_id IS NOT NULL THEN
        PERFORM id FROM public.hospitals WHERE id=v_hospital_id FOR UPDATE;
    END IF;
    UPDATE public.room_pricing SET room_name=payload->>'room_name',
        price_per_night=v_price,description=payload->>'description',updated_at=now()
    WHERE hospital_id IS NOT DISTINCT FROM v_hospital_id
      AND public.normalize_bed_category_key(room_type)=v_room_type;
    IF NOT FOUND THEN
        INSERT INTO public.room_pricing(hospital_id,room_type,room_name,price_per_night,description)
        VALUES(v_hospital_id,v_room_type,payload->>'room_name',v_price,payload->>'description');
    END IF;
    -- The current patient app prefers explicit snapshot prices. An explicit
    -- operator rate edit makes the maintained pricing row authoritative for that
    -- category. Preserve count, labels and other snapshot metadata.
    IF v_hospital_id IS NOT NULL THEN
        UPDATE public.hospitals
        SET bed_availability=jsonb_set(bed_availability,ARRAY[v_room_type],
            (bed_availability->v_room_type)-'price'-'base_price'-'price_per_night')
        WHERE id=v_hospital_id AND jsonb_typeof(bed_availability->v_room_type)='object'
          AND (bed_availability->v_room_type) ?| ARRAY['price','base_price','price_per_night'];
    END IF;
    RETURN jsonb_build_object('success', true);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.delete_service_pricing(target_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_hospital_id UUID;
    v_hospital_org_id UUID;
    v_row_exists BOOLEAN := FALSE;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    SELECT sp.hospital_id, h.organization_id
    INTO v_hospital_id, v_hospital_org_id
    FROM public.service_pricing sp
    LEFT JOIN public.hospitals h ON h.id = sp.hospital_id
    WHERE sp.id = target_id;

    v_row_exists := FOUND;
    IF NOT v_row_exists THEN
        RETURN jsonb_build_object('success', false, 'error', 'Pricing row not found');
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for pricing delete';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_hospital_id IS NULL THEN
                RAISE EXCEPTION 'Unauthorized: global pricing mutations require admin role';
            END IF;

            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_hospital_org_id THEN
                RAISE EXCEPTION 'Unauthorized: hospital outside actor organization';
            END IF;
        END IF;
    END IF;

    DELETE FROM public.service_pricing WHERE id = target_id;
    RETURN jsonb_build_object('success', true);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.delete_room_pricing(target_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_hospital_id UUID;
    v_hospital_org_id UUID;
    v_row_exists BOOLEAN := FALSE;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    SELECT rp.hospital_id, h.organization_id
    INTO v_hospital_id, v_hospital_org_id
    FROM public.room_pricing rp
    LEFT JOIN public.hospitals h ON h.id = rp.hospital_id
    WHERE rp.id = target_id;

    v_row_exists := FOUND;
    IF NOT v_row_exists THEN
        RETURN jsonb_build_object('success', false, 'error', 'Pricing row not found');
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role IS NULL OR v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for pricing delete';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_hospital_id IS NULL THEN
                RAISE EXCEPTION 'Unauthorized: global pricing mutations require admin role';
            END IF;

            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_hospital_org_id THEN
                RAISE EXCEPTION 'Unauthorized: hospital outside actor organization';
            END IF;
        END IF;
    END IF;

    DELETE FROM public.room_pricing WHERE id = target_id;
    RETURN jsonb_build_object('success', true);
END;
$function$
;

REVOKE ALL ON FUNCTION public.discharge_patient(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.cancel_bed_reservation(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.complete_trip(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.cancel_trip(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_hospital_availability(UUID, INTEGER, INTEGER, TEXT, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.upsert_service_pricing(JSONB) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.upsert_room_pricing(JSONB) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.delete_service_pricing(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.delete_room_pricing(UUID) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.discharge_patient(TEXT) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.cancel_bed_reservation(TEXT) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.complete_trip(TEXT) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.cancel_trip(TEXT) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.update_hospital_availability(UUID, INTEGER, INTEGER, TEXT, INTEGER) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.upsert_service_pricing(JSONB) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.upsert_room_pricing(JSONB) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.delete_service_pricing(UUID) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.delete_room_pricing(UUID) TO authenticated, service_role;

-- Missing updated_at triggers for pricing tables
CREATE TRIGGER handle_service_pricing_updated_at BEFORE UPDATE ON public.service_pricing FOR EACH ROW EXECUTE PROCEDURE public.handle_updated_at();
CREATE TRIGGER handle_room_pricing_updated_at BEFORE UPDATE ON public.room_pricing FOR EACH ROW EXECUTE PROCEDURE public.handle_updated_at();

-- Pricing Indexes
CREATE INDEX IF NOT EXISTS idx_service_pricing_type ON public.service_pricing(service_type);
CREATE INDEX IF NOT EXISTS idx_service_pricing_hospital ON public.service_pricing(hospital_id);
CREATE INDEX IF NOT EXISTS idx_room_pricing_type ON public.room_pricing(room_type);
CREATE INDEX IF NOT EXISTS idx_room_pricing_hospital ON public.room_pricing(hospital_id);

-- ================================================================
-- Integrated Fix Pack (2026-03-02): Deterministic Emergency State
-- Source: consolidated from temporary fix migrations
-- ================================================================

-- Deterministic and safe ambulance status mutation.
CREATE OR REPLACE FUNCTION public.update_ambulance_status(
    p_ambulance_id UUID,
    p_status TEXT,
    p_location JSONB DEFAULT NULL,
    p_eta TIMESTAMPTZ DEFAULT NULL,
    p_current_call UUID DEFAULT NULL
)
RETURNS JSONB AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_hospital_id UUID;
    v_prev_status TEXT;
    v_location geometry;
BEGIN
    IF NOT v_is_service_role THEN
        RAISE EXCEPTION 'Legacy ambulance status mutation is restricted to service_role';
    END IF;

    IF p_status NOT IN ('available', 'dispatched', 'en_route', 'on_scene', 'returning', 'maintenance', 'offline', 'on_trip') THEN
        RETURN jsonb_build_object('error', 'Invalid status', 'code', 'INVALID_STATUS');
    END IF;

    SELECT hospital_id, status
    INTO v_hospital_id, v_prev_status
    FROM public.ambulances
    WHERE id = p_ambulance_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('error', 'Ambulance not found', 'code', 'NOT_FOUND');
    END IF;

    IF p_location IS NOT NULL THEN
        BEGIN
            v_location := ST_SetSRID(ST_GeomFromGeoJSON(p_location::TEXT), 4326);
        EXCEPTION WHEN OTHERS THEN
            v_location := NULL;
        END;
    END IF;

    UPDATE public.ambulances
    SET status = p_status,
        location = COALESCE(v_location, location),
        eta = COALESCE(p_eta, eta),
        current_call = COALESCE(p_current_call, current_call),
        updated_at = NOW()
    WHERE id = p_ambulance_id;

    IF v_hospital_id IS NOT NULL AND v_prev_status IS DISTINCT FROM p_status THEN
        UPDATE public.hospitals
        SET last_availability_update = NOW()
        WHERE id = v_hospital_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'ambulance_id', p_ambulance_id,
        'status', p_status,
        'updated_at', NOW()
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;


-- Bed discharge must use legal emergency status values.
CREATE OR REPLACE FUNCTION public.discharge_patient(request_uuid TEXT)
RETURNS BOOLEAN AS $$
DECLARE
    v_actor_id UUID := auth.uid();
    v_actor_role TEXT;
    v_actor_org_id UUID;
    v_request_org_id UUID;
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
BEGIN
    PERFORM set_config('ivisit.allow_emergency_status_write', '1', true);
    PERFORM set_config('ivisit.transition_source', 'discharge_patient', true);
    PERFORM set_config('ivisit.transition_reason', 'patient_discharged', true);
    IF v_actor_id IS NOT NULL THEN
        PERFORM set_config('ivisit.transition_actor_id', v_actor_id::TEXT, true);
    END IF;
    IF v_is_service_role THEN
        PERFORM set_config('ivisit.transition_actor_role', 'service_role', true);
    END IF;

    SELECT h.organization_id
    INTO v_request_org_id
    FROM public.emergency_requests er
    LEFT JOIN public.hospitals h ON h.id = er.hospital_id
    WHERE er.id = request_uuid::UUID
      AND er.service_type = 'bed'
    FOR UPDATE OF er;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF NOT v_is_service_role THEN
        IF v_actor_id IS NULL THEN
            RAISE EXCEPTION 'Unauthorized';
        END IF;

        SELECT role, organization_id
        INTO v_actor_role, v_actor_org_id
        FROM public.profiles
        WHERE id = v_actor_id;

        IF v_actor_role NOT IN ('admin', 'org_admin', 'dispatcher') THEN
            RAISE EXCEPTION 'Unauthorized: insufficient role for bed discharge';
        END IF;

        IF v_actor_role IN ('org_admin', 'dispatcher') THEN
            IF v_actor_org_id IS NULL OR v_actor_org_id IS DISTINCT FROM v_request_org_id THEN
                RAISE EXCEPTION 'Unauthorized: request outside actor organization';
            END IF;
        END IF;
    END IF;

    UPDATE public.emergency_requests
    SET status = 'completed',
        completed_at = COALESCE(completed_at, NOW()),
        updated_at = NOW()
    WHERE id = request_uuid::UUID
      AND service_type = 'bed'
      AND status IN ('in_progress', 'accepted', 'arrived');

    RETURN FOUND;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;


-- Enforce RPC-only status mutations for deterministic state transitions.
CREATE OR REPLACE FUNCTION public.enforce_emergency_status_write_path()
RETURNS TRIGGER AS $$
DECLARE
    v_allow_status_write TEXT := current_setting('ivisit.allow_emergency_status_write', true);
BEGIN
    IF TG_OP = 'UPDATE'
       AND NEW.status IS DISTINCT FROM OLD.status
       AND pg_trigger_depth() <= 1
       AND COALESCE(v_allow_status_write, '0') <> '1' THEN
        RAISE EXCEPTION 'Direct emergency status updates are blocked; use canonical emergency RPCs'
            USING ERRCODE = '42501';
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_enforce_emergency_status_write_path ON public.emergency_requests;
CREATE TRIGGER trg_enforce_emergency_status_write_path
BEFORE UPDATE OF status ON public.emergency_requests
FOR EACH ROW
EXECUTE FUNCTION public.enforce_emergency_status_write_path();

CREATE OR REPLACE FUNCTION public.log_emergency_status_transition()
RETURNS TRIGGER AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_claim_role TEXT := NULLIF(v_claims->>'role', '');
    v_actor_setting TEXT := NULLIF(current_setting('ivisit.transition_actor_id', true), '');
    v_actor_user_id UUID;
    v_actor_role TEXT := NULLIF(current_setting('ivisit.transition_actor_role', true), '');
    v_source TEXT := NULLIF(current_setting('ivisit.transition_source', true), '');
    v_reason TEXT := NULLIF(current_setting('ivisit.transition_reason', true), '');
    v_transition_metadata JSONB := '{}'::JSONB;
    v_metadata_setting TEXT := NULLIF(current_setting('ivisit.transition_metadata', true), '');
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN
        RETURN NEW;
    END IF;

    IF v_actor_setting IS NOT NULL AND v_actor_setting ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN
        v_actor_user_id := v_actor_setting::UUID;
    ELSE
        v_actor_user_id := auth.uid();
    END IF;

    IF v_actor_role IS NULL AND v_actor_user_id IS NOT NULL THEN
        SELECT role INTO v_actor_role
        FROM public.profiles
        WHERE id = v_actor_user_id;
    END IF;

    IF v_actor_role IS NULL THEN
        v_actor_role := COALESCE(v_claim_role, 'system');
    END IF;

    IF v_source IS NULL THEN
        IF TG_OP = 'INSERT' THEN
            v_source := 'emergency_request_insert';
        ELSIF pg_trigger_depth() > 1 THEN
            v_source := 'trigger_chain';
        ELSIF v_claim_role = 'service_role' THEN
            v_source := 'service_role';
        ELSE
            v_source := 'direct_update';
        END IF;
    END IF;

    IF v_reason IS NULL THEN
        IF TG_OP = 'INSERT' THEN
            v_reason := 'initial_status';
        ELSE
            v_reason := 'status_transition';
        END IF;
    END IF;

    IF v_metadata_setting IS NOT NULL THEN
        BEGIN
            v_transition_metadata := v_metadata_setting::JSONB;
        EXCEPTION WHEN OTHERS THEN
            v_transition_metadata := jsonb_build_object('metadata_parse_error', true, 'raw', v_metadata_setting);
        END;
    END IF;

    v_transition_metadata := COALESCE(v_transition_metadata, '{}'::JSONB)
        || jsonb_build_object(
            'trigger_op', TG_OP,
            'trigger_depth', pg_trigger_depth(),
            'jwt_role', COALESCE(v_claim_role, ''),
            'txid', txid_current()::TEXT
        );

    INSERT INTO public.emergency_status_transitions (
        emergency_request_id,
        from_status,
        to_status,
        actor_user_id,
        actor_role,
        source,
        reason,
        transition_metadata,
        request_snapshot,
        occurred_at
    )
    VALUES (
        NEW.id,
        CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE OLD.status END,
        NEW.status,
        v_actor_user_id,
        v_actor_role,
        v_source,
        v_reason,
        v_transition_metadata,
        to_jsonb(NEW),
        NOW()
    );

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_log_emergency_status_transition ON public.emergency_requests;
CREATE TRIGGER trg_log_emergency_status_transition
AFTER INSERT OR UPDATE OF status ON public.emergency_requests
FOR EACH ROW
EXECUTE FUNCTION public.log_emergency_status_transition();


-- BEGIN CONSOLE_PAYMENT_RETRY_TRANSITION
-- Canonical emergency status transition guard.
CREATE OR REPLACE FUNCTION public.is_valid_emergency_status_transition(
    p_current_status TEXT,
    p_next_status TEXT
)
RETURNS BOOLEAN AS $$
DECLARE
    v_current TEXT := LOWER(COALESCE(NULLIF(p_current_status, ''), ''));
    v_next TEXT := LOWER(COALESCE(NULLIF(p_next_status, ''), ''));
BEGIN
    IF v_current = '' OR v_next = '' THEN
        RETURN FALSE;
    END IF;

    IF v_current = v_next THEN
        RETURN TRUE;
    END IF;

    CASE v_current
        WHEN 'pending_approval' THEN
            RETURN v_next IN ('in_progress', 'cancelled', 'payment_declined');
        WHEN 'in_progress' THEN
            RETURN v_next IN ('accepted', 'completed', 'cancelled', 'payment_declined');
        WHEN 'payment_declined' THEN
            RETURN v_next = 'pending_approval';
        WHEN 'accepted' THEN
            RETURN v_next IN ('in_progress', 'arrived', 'completed', 'cancelled');
        WHEN 'arrived' THEN
            RETURN v_next IN ('completed', 'cancelled');
        ELSE
            RETURN FALSE;
    END CASE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
-- END CONSOLE_PAYMENT_RETRY_TRANSITION

CREATE OR REPLACE FUNCTION public.validate_emergency_status_transition()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT public.is_valid_emergency_status_transition(OLD.status, NEW.status) THEN
            RAISE EXCEPTION 'Illegal emergency status transition: % -> %', OLD.status, NEW.status
                USING ERRCODE = '23514';
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_validate_emergency_status_transition ON public.emergency_requests;
CREATE TRIGGER trg_validate_emergency_status_transition
BEFORE UPDATE OF status ON public.emergency_requests
FOR EACH ROW
EXECUTE FUNCTION public.validate_emergency_status_transition();
