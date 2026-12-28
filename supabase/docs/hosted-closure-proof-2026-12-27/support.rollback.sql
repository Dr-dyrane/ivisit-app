DO $proof$
DECLARE a uuid:='060e77d0-bb5b-4492-99c4-ce3c34bf89c0'; b uuid:='33f0006d-fde5-485b-8a7b-48d317a8b9ab'; x uuid:='d0b7b10b-e896-4dc0-a310-cc1fe3842ab6'; t uuid:='125faa54-1c43-433e-9938-40628e754b49';
BEGIN
PERFORM set_config('lock_timeout','2000ms',true);
PERFORM set_config('statement_timeout','20000ms',true);
EXECUTE $definition$CREATE OR REPLACE FUNCTION public.notify_support_ticket_status_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public
AS $support_notification$
DECLARE
    v_title text;
    v_message text;
BEGIN
    IF NEW.status IS NOT DISTINCT FROM OLD.status
       OR NEW.user_id IS NULL
       OR NEW.user_id IS DISTINCT FROM OLD.user_id
       OR NEW.id IS DISTINCT FROM OLD.id THEN
        RETURN NEW;
    END IF;
    CASE NEW.status
        WHEN 'in_progress' THEN
            v_title := 'Support is on it';
            v_message := 'Your support request is being reviewed.';
        WHEN 'resolved' THEN
            v_title := 'Support request resolved';
            v_message := 'Your support request has been marked resolved.';
        WHEN 'closed' THEN
            v_title := 'Support request closed';
            v_message := 'Your support request has been closed.';
        WHEN 'open' THEN
            v_title := 'Support request reopened';
            v_message := 'Your support request is open again.';
        ELSE RETURN NEW;
    END CASE;
    PERFORM public.emit_canonical_notification(
        'support_ticket:' || NEW.id || ':status:' || NEW.status || ':' ||
            (EXTRACT(EPOCH FROM NEW.updated_at) * 1000000)::bigint,
        NEW.user_id, 'support', v_title, v_message, 'normal', 'view_ticket', NEW.id,
        jsonb_build_object('id', NEW.id, 'ticketId', NEW.id),
        jsonb_build_object('eventName', 'support.status.' || NEW.status,
            'ticketId', NEW.id, 'status', NEW.status),
        'headset-outline', CASE WHEN NEW.status = 'resolved' THEN 'success' ELSE 'info' END
    );
    RETURN NEW;
END;
$support_notification$;
$definition$;
REVOKE ALL ON FUNCTION public.notify_support_ticket_status_change() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER on_support_ticket_status_notification AFTER UPDATE OF status ON public.support_tickets FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.notify_support_ticket_status_change();
INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
SELECT z,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',z::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false FROM unnest(ARRAY[a,b,x]) z;
UPDATE public.profiles SET role='admin' WHERE id=b;
IF NOT ((SELECT count(*)=3 FROM public.profiles WHERE id IN (a,b,x))) THEN RAISE EXCEPTION 'synthetic profiles not created'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','060e77d0-bb5b-4492-99c4-ce3c34bf89c0')::text,true); PERFORM set_config('request.jwt.claim.sub','060e77d0-bb5b-4492-99c4-ce3c34bf89c0',true);
INSERT INTO public.support_tickets(id,user_id,subject,message) VALUES(t,a,'Synthetic support proof','SYNTHETIC-PRIVATE');
UPDATE public.support_tickets SET message='SYNTHETIC-PRIVATE-EDIT' WHERE id=t;
BEGIN UPDATE public.support_tickets SET status='resolved' WHERE id=t; RAISE EXCEPTION 'owner transition allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
IF NOT ((SELECT count(*)=0 FROM public.notifications WHERE target_id=t)) THEN RAISE EXCEPTION 'owner generated notification'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','d0b7b10b-e896-4dc0-a310-cc1fe3842ab6')::text,true); PERFORM set_config('request.jwt.claim.sub','d0b7b10b-e896-4dc0-a310-cc1fe3842ab6',true);
BEGIN UPDATE public.support_tickets SET status='resolved' WHERE id=t; RAISE EXCEPTION 'foreign transition allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','33f0006d-fde5-485b-8a7b-48d317a8b9ab')::text,true); PERFORM set_config('request.jwt.claim.sub','33f0006d-fde5-485b-8a7b-48d317a8b9ab',true);
UPDATE public.support_tickets SET status='in_progress' WHERE id=t;
UPDATE public.support_tickets SET status='in_progress' WHERE id=t;
UPDATE public.support_tickets SET assigned_to=b WHERE id=t;
IF NOT ((SELECT count(*)=1 FROM public.notifications WHERE target_id=t AND user_id=a AND action_type='view_ticket' AND action_data->>'ticketId'=t::text AND metadata->>'status'='in_progress')) THEN RAISE EXCEPTION 'missing exact owner receipt'; END IF;
BEGIN UPDATE public.support_tickets SET status='resolved' WHERE id=t; RAISE EXCEPTION 'TEST_ROLLBACK'; EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'TEST_ROLLBACK' THEN RAISE; END IF; END;
IF NOT ((SELECT count(*)=1 FROM public.notifications WHERE target_id=t)) THEN RAISE EXCEPTION 'rollback left event'; END IF;
UPDATE public.support_tickets SET status='resolved' WHERE id=t;
UPDATE public.support_tickets SET status='closed' WHERE id=t;
UPDATE public.support_tickets SET status='open' WHERE id=t;
IF NOT ((SELECT count(*)=4 AND count(distinct event_key)=4 AND bool_and(user_id=a AND action_type='view_ticket' AND action_data->>'ticketId'=t::text AND message NOT LIKE '%SYNTHETIC%' AND title NOT LIKE '%SYNTHETIC%') FROM public.notifications WHERE target_id=t)) THEN RAISE EXCEPTION 'lifecycle receipt mismatch'; END IF;
IF NOT (NOT has_function_privilege('anon','public.notify_support_ticket_status_change()','EXECUTE') AND NOT has_function_privilege('authenticated','public.notify_support_ticket_status_change()','EXECUTE')) THEN RAISE EXCEPTION 'producer exposed'; END IF;
RAISE EXCEPTION 'IVISIT_SUPPORT_HOSTED_ROLLBACK_PASS';
END $proof$;