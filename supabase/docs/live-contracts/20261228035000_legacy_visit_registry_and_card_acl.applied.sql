-- One-time repair of four old missing Visit display-ID registry rows only.
-- No visit row, ID, label, or clinical state is modified.
DO $repair$
DECLARE
  missing_count integer;
  wrong_scope integer;
  inserted_count integer;
BEGIN
  SELECT count(*), count(*) FILTER (
    WHERE v.created_at::date NOT IN (DATE '2026-02-23', DATE '2026-02-24')
       OR v.display_id IS NULL
       OR EXISTS (SELECT 1 FROM public.id_mappings x WHERE x.entity_id = v.id)
  ) INTO missing_count, wrong_scope
  FROM public.visits v
  LEFT JOIN public.id_mappings m ON m.display_id = v.display_id
  WHERE m.display_id IS NULL;
  IF missing_count NOT IN (0,4) OR wrong_scope <> 0 THEN
    RAISE EXCEPTION 'Unexpected visit registry scope: %, %',missing_count,wrong_scope;
  END IF;
  IF missing_count = 4 THEN
    INSERT INTO public.id_mappings(entity_id,display_id,entity_type)
    SELECT v.id,v.display_id,'visit'
    FROM public.visits v
    WHERE v.created_at::date IN (DATE '2026-02-23',DATE '2026-02-24')
      AND v.display_id IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.id_mappings m WHERE m.display_id=v.display_id)
      AND NOT EXISTS (SELECT 1 FROM public.id_mappings m WHERE m.entity_id=v.id);
    GET DIAGNOSTICS inserted_count = ROW_COUNT;
    IF inserted_count <> 4 THEN RAISE EXCEPTION 'Unexpected inserted count: %',inserted_count; END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.visits v LEFT JOIN public.id_mappings m ON m.display_id=v.display_id
             WHERE m.display_id IS NULL OR m.entity_id IS DISTINCT FROM v.id OR m.entity_type IS DISTINCT FROM 'visit') THEN
    RAISE EXCEPTION 'Visit registry postcondition failed';
  END IF;
END $repair$;

-- Align grant boundary with existing service-role guard; no function-body changes.
REVOKE ALL ON FUNCTION public.complete_card_payment(TEXT, JSONB, NUMERIC) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fail_card_payment(TEXT, JSONB, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_card_payment(TEXT, JSONB, NUMERIC) TO service_role;
GRANT EXECUTE ON FUNCTION public.fail_card_payment(TEXT, JSONB, TEXT) TO service_role;

DO $verify$
BEGIN
 IF has_function_privilege('anon','public.complete_card_payment(text,jsonb,numeric)','EXECUTE')
 OR has_function_privilege('authenticated','public.complete_card_payment(text,jsonb,numeric)','EXECUTE')
 OR has_function_privilege('anon','public.fail_card_payment(text,jsonb,text)','EXECUTE')
 OR has_function_privilege('authenticated','public.fail_card_payment(text,jsonb,text)','EXECUTE')
 OR NOT has_function_privilege('service_role','public.complete_card_payment(text,jsonb,numeric)','EXECUTE')
 OR NOT has_function_privilege('service_role','public.fail_card_payment(text,jsonb,text)','EXECUTE')
 THEN RAISE EXCEPTION 'Card settlement ACL postcondition failed'; END IF;
END $verify$;
