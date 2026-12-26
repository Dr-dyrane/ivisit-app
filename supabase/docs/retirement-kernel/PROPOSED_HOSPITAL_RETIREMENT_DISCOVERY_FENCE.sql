-- Review-only overlay. Apply only after marker exists in disposable fixture.
BEGIN;
DO $$ BEGIN
 IF current_setting('ivisit.retirement_disposable_fixture',true) IS DISTINCT FROM 'yes'
 THEN RAISE EXCEPTION 'Disposable fixture required'; END IF;
END $$;
CREATE FUNCTION public._retirement_discovery_text(value text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT lower(regexp_replace(btrim(COALESCE(value,'')),'[[:space:]]+',' ','g'));
$$;
REVOKE ALL ON FUNCTION public._retirement_discovery_text(text) FROM PUBLIC,anon,authenticated,service_role;

-- Canonical donor: PROPOSED_HOSPITAL_CREATE_CONTRACT.sql
-- managed_facility_identity_key() uses lower + whitespace fold + chr(31).
-- Share exact seed=42 lock; never an independent identity namespace.
CREATE FUNCTION public._retirement_discovery_identity_key(n text,a text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT public._retirement_discovery_text(n)||chr(31)||public._retirement_discovery_text(a);
$$;
REVOKE ALL ON FUNCTION public._retirement_discovery_identity_key(text,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public._retirement_guard_discovery_identity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE k text:=public._retirement_discovery_identity_key(NEW.name,NEW.address);
BEGIN
 IF TG_OP='UPDATE' AND k=public._retirement_discovery_identity_key(OLD.name,OLD.address) AND NEW.place_id IS NOT DISTINCT FROM OLD.place_id THEN RETURN NEW; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(k,42));
 IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id IS DISTINCT FROM NEW.id AND h.retired_at IS NOT NULL AND
  (public._retirement_discovery_identity_key(h.name,h.address)=k OR (NEW.place_id IS NOT NULL AND NEW.place_id=h.place_id)))
 THEN RAISE EXCEPTION 'Retired facility identity cannot be rediscovered' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER yy_retirement_guard_discovery_identity BEFORE INSERT OR UPDATE OF name,address,place_id ON public.hospitals FOR EACH ROW EXECUTE FUNCTION public._retirement_guard_discovery_identity();
REVOKE ALL ON FUNCTION public._retirement_guard_discovery_identity() FROM PUBLIC,anon,authenticated,service_role;

-- Raw provider persistence and approval serialize against identical identity.
-- Approval must not retire if another canonical UUID already has that identity.
CREATE OR REPLACE FUNCTION public.approve_hospital_retirement_review(hid uuid,token uuid,note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE actor uuid:=auth.uid(); k text; verified_key text;
BEGIN
 IF actor IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=actor AND role='admin') THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
 SELECT public._retirement_discovery_identity_key(name,address) INTO k FROM public.hospitals WHERE id=hid;
 IF NOT FOUND THEN RAISE EXCEPTION 'Unknown facility'; END IF;
 IF NOT pg_try_advisory_xact_lock(hashtextextended(k,42)) THEN RAISE EXCEPTION 'Facility identity busy; retry' USING ERRCODE='55P03'; END IF;
 -- Acquire facility exclusive before touching its row, as private kernel does.
 IF NOT pg_try_advisory_xact_lock(hashtextextended('hospital-lifecycle:'||hid::text,0)) THEN RAISE EXCEPTION 'Facility busy; retry' USING ERRCODE='55P03'; END IF;
 SELECT public._retirement_discovery_identity_key(name,address) INTO verified_key FROM public.hospitals WHERE id=hid FOR UPDATE NOWAIT;
 IF verified_key IS DISTINCT FROM k THEN RAISE EXCEPTION 'Facility identity changed; retry'; END IF;
 IF EXISTS(SELECT 1 FROM public.hospitals h WHERE h.id<>hid AND public._retirement_discovery_identity_key(h.name,h.address)=k)
 THEN RETURN jsonb_build_object('state','blocked','blockers',jsonb_build_object('duplicate_identity',1)); END IF;
 RETURN public._approve_unused_hospital_retirement(hid,token,note);
END $$;
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) TO authenticated;

-- Privileged Edge only. Receives bounded candidate identities; returns ordinal
-- matches only, no hospital records or private reasons. No RLS changes for
-- historical direct getById hydration.
CREATE FUNCTION public.retired_provider_discovery_ordinals(candidates jsonb)
RETURNS integer[] LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE result integer[];
BEGIN
 IF jsonb_typeof(candidates) IS DISTINCT FROM 'array' OR jsonb_array_length(candidates)>250 THEN RAISE EXCEPTION 'Invalid discovery batch'; END IF;
 SELECT COALESCE(array_agg(i::integer ORDER BY i),ARRAY[]::integer[]) INTO result
 FROM jsonb_array_elements(candidates) WITH ORDINALITY AS c(j,i)
 WHERE EXISTS(
 SELECT 1 FROM public.hospitals h WHERE h.retired_at IS NOT NULL AND (
 h.id=public._retirement_uuid_or_null(c.j->>'id') OR
 (NULLIF(btrim(c.j->>'place_id'),'') IS NOT NULL AND h.place_id=btrim(c.j->>'place_id')) OR
 (public._retirement_discovery_text(c.j->>'name')<>'' AND public._retirement_discovery_text(c.j->>'address')<>''
  AND public._retirement_discovery_text(h.name)=public._retirement_discovery_text(c.j->>'name')
  AND public._retirement_discovery_text(h.address)=public._retirement_discovery_text(c.j->>'address'))
 ));
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.retired_provider_discovery_ordinals(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.retired_provider_discovery_ordinals(jsonb) TO service_role;
COMMIT;
