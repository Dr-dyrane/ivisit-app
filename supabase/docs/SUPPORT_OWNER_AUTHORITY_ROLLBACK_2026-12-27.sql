DO $proof$ DECLARE a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid(); t uuid; v_admin uuid; BEGIN
EXECUTE $definition$-- Owner controls submitted content; lifecycle and assignment belong to support.
-- Preserve existing owner create/read/edit and requester-selected priority.
CREATE OR REPLACE FUNCTION public.guard_support_ticket_owner_authority()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER
SET search_path TO public, pg_temp
AS $support_guard$
DECLARE
    v_role text := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role';
    v_actor uuid := auth.uid();
BEGIN
    IF v_role = 'service_role'
       OR (v_role IS NULL AND current_user IN ('postgres', 'supabase_admin', 'service_role'))
       OR public.p_is_admin() THEN
        IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
        RETURN NEW;
    END IF;

    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'SUPPORT_TICKET_ACCESS_DENIED' USING ERRCODE = '42501';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'SUPPORT_TICKET_DELETE_DENIED' USING ERRCODE = '42501';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.user_id IS DISTINCT FROM v_actor
           OR NEW.status IS DISTINCT FROM 'open'
           OR NEW.assigned_to IS NOT NULL
           OR (NEW.organization_id IS NOT NULL AND NOT EXISTS (
               SELECT 1 FROM public.profiles p
               WHERE p.id = v_actor AND p.organization_id = NEW.organization_id
           )) THEN
            RAISE EXCEPTION 'SUPPORT_TICKET_INITIAL_AUTHORITY_DENIED' USING ERRCODE = '42501';
        END IF;
        NEW.created_at := now();
        NEW.updated_at := NEW.created_at;
        RETURN NEW;
    END IF;
    IF OLD.user_id IS DISTINCT FROM v_actor
       OR NEW.id IS DISTINCT FROM OLD.id
       OR NEW.user_id IS DISTINCT FROM OLD.user_id
       OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.assigned_to IS DISTINCT FROM OLD.assigned_to THEN
        RAISE EXCEPTION 'SUPPORT_TICKET_LIFECYCLE_AUTHORITY_DENIED' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END;
$support_guard$;
$definition$;
REVOKE ALL ON FUNCTION public.guard_support_ticket_owner_authority() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS guard_support_ticket_owner_authority ON public.support_tickets;
CREATE TRIGGER guard_support_ticket_owner_authority
BEFORE INSERT OR UPDATE OR DELETE ON public.support_tickets
FOR EACH ROW EXECUTE FUNCTION public.guard_support_ticket_owner_authority();

CREATE TEMP TABLE ivisit_support_proof_20261227 (LIKE public.support_tickets INCLUDING DEFAULTS INCLUDING CONSTRAINTS);
CREATE TRIGGER support_proof_owner BEFORE INSERT OR UPDATE OR DELETE ON ivisit_support_proof_20261227 FOR EACH ROW EXECUTE FUNCTION public.guard_support_ticket_owner_authority();
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub',a)::text,true);
PERFORM set_config('request.jwt.claim.sub',a::text,true);
INSERT INTO ivisit_support_proof_20261227 (user_id,subject,message,priority) VALUES(a,'synthetic','synthetic','high') RETURNING id INTO t;
UPDATE ivisit_support_proof_20261227 SET subject='edited',priority='low' WHERE id=t;
IF NOT EXISTS(SELECT 1 FROM ivisit_support_proof_20261227 WHERE id=t AND subject='edited' AND priority='low' AND status='open') THEN RAISE EXCEPTION 'own edit failed'; END IF;
BEGIN INSERT INTO ivisit_support_proof_20261227 (user_id,subject,message,status) VALUES(a,'x','x','resolved'); RAISE EXCEPTION 'forged status allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN INSERT INTO ivisit_support_proof_20261227 (user_id,subject,message,assigned_to) VALUES(a,'x','x',b); RAISE EXCEPTION 'forged assignment allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN INSERT INTO ivisit_support_proof_20261227 (user_id,subject,message,organization_id) VALUES(a,'x','x',b); RAISE EXCEPTION 'forged organization allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN UPDATE ivisit_support_proof_20261227 SET assigned_to=b WHERE id=t; RAISE EXCEPTION 'owner reassignment allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN UPDATE ivisit_support_proof_20261227 SET status='resolved' WHERE id=t; RAISE EXCEPTION 'owner resolution allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN UPDATE ivisit_support_proof_20261227 SET user_id=b WHERE id=t; RAISE EXCEPTION 'owner transfer allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
BEGIN DELETE FROM ivisit_support_proof_20261227 WHERE id=t; RAISE EXCEPTION 'owner deletion allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub',b)::text,true);
PERFORM set_config('request.jwt.claim.sub',b::text,true);
BEGIN UPDATE ivisit_support_proof_20261227 SET subject='foreign' WHERE id=t; RAISE EXCEPTION 'foreign edit allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','service_role')::text,true);
UPDATE ivisit_support_proof_20261227 SET status='in_progress',assigned_to=b WHERE id=t;
IF NOT EXISTS(SELECT 1 FROM ivisit_support_proof_20261227 WHERE id=t AND status='in_progress' AND assigned_to=b) THEN RAISE EXCEPTION 'service assignment failed'; END IF;
DELETE FROM ivisit_support_proof_20261227 WHERE id=t;
IF EXISTS(SELECT 1 FROM ivisit_support_proof_20261227 WHERE id=t) THEN RAISE EXCEPTION 'service cleanup failed'; END IF;

SELECT id INTO v_admin FROM public.profiles WHERE role='admin' LIMIT 1;
IF v_admin IS NULL THEN RAISE EXCEPTION 'No existing admin identity to prove role'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub',v_admin)::text,true);
PERFORM set_config('request.jwt.claim.sub',v_admin::text,true);
INSERT INTO ivisit_support_proof_20261227 (user_id,subject,message,status,assigned_to) VALUES(a,'admin proof','temporary','in_progress',v_admin) RETURNING id INTO t;
UPDATE ivisit_support_proof_20261227 SET status='resolved' WHERE id=t;
IF NOT EXISTS(SELECT 1 FROM ivisit_support_proof_20261227 WHERE id=t AND status='resolved') THEN RAISE EXCEPTION 'admin lifecycle failed'; END IF;
DELETE FROM ivisit_support_proof_20261227 WHERE id=t;

DROP TABLE ivisit_support_proof_20261227;

RAISE EXCEPTION 'SUPPORT_AUTHORITY_ROLLBACK_OK'; END $proof$;