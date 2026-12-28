DO $proof$
DECLARE aa uuid:='e452ab13-8be6-41b8-9917-ba43db6b5950'; bb uuid:='f567e7b4-6e8b-4666-b6a3-c5ccf4f9f9a0'; patient uuid:='789515f8-00b8-4ea9-928f-07266918da29'; org uuid:='3e1ba2f0-49cc-4424-a542-522e8297f3b9'; other_org uuid:='6c69d68a-686c-4ff0-bfca-d89b17cc356f'; r_id uuid:='ad3a8e5b-a439-41f4-86d3-80bc9ef39f0f'; r2 uuid:='7c2453a3-acde-420b-821e-a9ca56d66cf0'; w uuid; first jsonb; replay jsonb; result jsonb;
BEGIN
PERFORM set_config('lock_timeout','2000ms',true);
PERFORM set_config('statement_timeout','25000ms',true);
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.reserve_organization_payout(
    p_actor_id UUID,
    p_organization_id UUID,
    p_request_id UUID,
    p_amount NUMERIC,
    p_currency TEXT
)
RETURNS JSONB AS $$
DECLARE
    v_wallet public.organization_wallets%ROWTYPE;
    v_account TEXT;
    v_key TEXT := 'ivisit:payout:request:' || p_request_id::TEXT;
    v_currency TEXT := UPPER(BTRIM(COALESCE(p_currency, '')));
    v_existing public.wallet_ledger%ROWTYPE;
BEGIN
    IF COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::JSONB->>'role', '') <> 'service_role' THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;
    -- USD is the existing Console payout contract; avoid silently treating other minor units as cents.
    IF p_actor_id IS NULL OR p_organization_id IS NULL OR p_request_id IS NULL
       OR p_amount IS NULL OR p_amount::TEXT IN ('NaN', 'Infinity', '-Infinity')
       OR p_amount <= 0 OR p_amount <> ROUND(p_amount, 2) OR p_amount > 999999.99
       OR v_currency <> 'USD' THEN
        RAISE EXCEPTION 'Invalid payout request';
    END IF;

    PERFORM 1 FROM public.profiles p
    WHERE p.id = p_actor_id AND (p.role = 'admin' OR
        (p.role = 'org_admin' AND p.organization_id = p_organization_id))
    FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unauthorized payout scope'; END IF;

    SELECT o.stripe_account_id INTO v_account
    FROM public.organizations o WHERE o.id = p_organization_id FOR SHARE;
    IF NULLIF(BTRIM(v_account), '') IS NULL THEN RAISE EXCEPTION 'Payout account unavailable'; END IF;

    SELECT w.* INTO v_wallet FROM public.organization_wallets w
    WHERE w.organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND OR UPPER(COALESCE(v_wallet.currency, '')) <> v_currency THEN
        RAISE EXCEPTION 'Organization wallet unavailable';
    END IF;

    SELECT l.* INTO v_existing FROM public.wallet_ledger l WHERE l.idempotency_key = v_key;
    IF FOUND THEN
        IF v_existing.wallet_id IS DISTINCT FROM v_wallet.id
           OR v_existing.amount IS DISTINCT FROM -p_amount
           OR v_existing.metadata->>'actor_id' IS DISTINCT FROM p_actor_id::TEXT
           OR v_existing.metadata->>'currency' IS DISTINCT FROM v_currency
           OR v_existing.metadata->>'stripe_account_id' IS DISTINCT FROM v_account THEN
            RAISE EXCEPTION 'Payout request identity conflict';
        END IF;
        RETURN jsonb_build_object(
            'success', true, 'ledger_id', v_existing.id, 'stripe_account_id', v_account,
            'payout_id', v_existing.external_reference, 'status', v_existing.metadata->>'status',
            -- Stripe idempotency keys can expire; never resubmit an ambiguous old request.
            'should_send', v_existing.transaction_type = 'payout_pending'
              AND v_existing.external_reference IS NULL
              AND v_existing.created_at > NOW() - INTERVAL '20 hours');
    END IF;

    IF COALESCE(v_wallet.balance, 0) < p_amount THEN RAISE EXCEPTION 'Insufficient wallet balance'; END IF;

    INSERT INTO public.wallet_ledger(wallet_id, amount, transaction_type, description, idempotency_key, metadata)
    VALUES(v_wallet.id, -p_amount, 'payout_pending', 'Payout pending',
        v_key, jsonb_build_object('source', 'organization-payout', 'status', 'pending',
            'actor_id', p_actor_id, 'organization_id', p_organization_id,
            'currency', v_currency, 'stripe_account_id', v_account))
    RETURNING * INTO v_existing;

    UPDATE public.organization_wallets
    SET balance = COALESCE(balance, 0) - p_amount, updated_at = NOW()
    WHERE id = v_wallet.id;

    RETURN jsonb_build_object('success', true, 'ledger_id', v_existing.id,
        'stripe_account_id', v_account, 'status', 'pending', 'should_send', true,
        'payout_id', NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;$ddl$;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.apply_organization_payout_state(
    p_request_id UUID,
    p_payout_id TEXT,
    p_stripe_account_id TEXT,
    p_amount NUMERIC,
    p_currency TEXT,
    p_state TEXT
)
RETURNS JSONB AS $$
DECLARE
    v_key TEXT := 'ivisit:payout:request:' || p_request_id::TEXT;
    v_wallet_id UUID;
    v_reservation public.wallet_ledger%ROWTYPE;
    v_status TEXT;
BEGIN
    IF COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::JSONB->>'role', '') <> 'service_role' THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;
    IF p_request_id IS NULL OR NULLIF(BTRIM(p_payout_id), '') IS NULL
       OR NULLIF(BTRIM(p_stripe_account_id), '') IS NULL
       OR p_amount IS NULL OR p_amount <= 0
       OR p_state IS NULL OR p_state NOT IN ('pending', 'paid', 'failed', 'canceled') THEN
        RAISE EXCEPTION 'Invalid payout receipt';
    END IF;

    SELECT l.wallet_id INTO v_wallet_id FROM public.wallet_ledger l WHERE l.idempotency_key = v_key;
    IF NOT FOUND THEN RAISE EXCEPTION 'Payout reservation missing'; END IF;

    -- Consistent wallet-first lock ordering with the reservation and legacy paid webhook paths.
    PERFORM 1 FROM public.organization_wallets w WHERE w.id = v_wallet_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Payout wallet missing'; END IF;
    SELECT l.* INTO v_reservation FROM public.wallet_ledger l WHERE l.idempotency_key = v_key FOR UPDATE;
    IF NOT FOUND OR v_reservation.wallet_id IS DISTINCT FROM v_wallet_id
       OR v_reservation.amount IS DISTINCT FROM -p_amount
       OR v_reservation.metadata->>'source' IS DISTINCT FROM 'organization-payout'
       OR v_reservation.metadata->>'stripe_account_id' IS DISTINCT FROM p_stripe_account_id
       OR v_reservation.metadata->>'currency' IS DISTINCT FROM UPPER(COALESCE(p_currency, ''))
       OR (v_reservation.external_reference IS NOT NULL AND v_reservation.external_reference <> p_payout_id) THEN
        RAISE EXCEPTION 'Payout receipt identity mismatch';
    END IF;
    IF EXISTS (SELECT 1 FROM public.wallet_ledger l WHERE l.wallet_id = v_wallet_id
         AND l.external_reference = p_payout_id AND l.id <> v_reservation.id
         AND l.transaction_type IN ('payout', 'payout_pending', 'payout_failed', 'payout_canceled')) THEN
        RAISE EXCEPTION 'Payout receipt already belongs to another ledger entry';
    END IF;

    v_status := v_reservation.metadata->>'status';
    -- Failure/cancellation is final; stale pending/paid events cannot resurrect a reversed payout.
    IF v_status IN ('failed', 'canceled') OR (v_status = 'paid' AND p_state IN ('pending', 'paid')) THEN
        RETURN jsonb_build_object('success', true, 'already_processed', true,
            'ledger_id', v_reservation.id, 'status', v_status, 'payout_id', p_payout_id);
    END IF;
    IF v_status NOT IN ('pending', 'paid') OR v_status IS NULL THEN RAISE EXCEPTION 'Invalid existing payout state'; END IF;

    IF p_state IN ('failed', 'canceled') THEN
        INSERT INTO public.wallet_ledger(wallet_id, amount, transaction_type, description, reference_id, external_reference, idempotency_key, metadata)
        VALUES(v_wallet_id, p_amount, 'adjustment', 'Payout reservation released', v_reservation.id,
            p_payout_id, v_key || ':release', jsonb_build_object('source', 'organization-payout', 'status', p_state))
        ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING;
        IF NOT FOUND THEN RAISE EXCEPTION 'Payout release identity conflict'; END IF;
        UPDATE public.organization_wallets SET balance = COALESCE(balance, 0) + p_amount, updated_at = NOW()
        WHERE id = v_wallet_id;
    END IF;

    UPDATE public.wallet_ledger
    SET external_reference = p_payout_id,
        transaction_type = CASE WHEN p_state = 'paid' THEN 'payout' ELSE 'payout_' || p_state END,
        description = CASE WHEN p_state = 'paid' THEN 'Payout to bank' ELSE 'Payout ' || p_state END,
        metadata = metadata || jsonb_build_object('status', p_state)
    WHERE id = v_reservation.id;

    RETURN jsonb_build_object('success', true, 'already_processed', false,
        'ledger_id', v_reservation.id, 'wallet_id', v_wallet_id, 'status', p_state, 'payout_id', p_payout_id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;$ddl$;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.get_organization_payout_receipt(
    p_organization_id UUID,
    p_request_id UUID
)
RETURNS JSONB AS $$
DECLARE
    v_actor UUID := auth.uid();
    v_receipt public.wallet_ledger%ROWTYPE;
BEGIN
    IF v_actor IS NULL OR p_organization_id IS NULL OR p_request_id IS NULL
       OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = v_actor
          AND (p.role = 'admin' OR (p.role = 'org_admin' AND p.organization_id = p_organization_id))) THEN
        RAISE EXCEPTION 'Unauthorized payout scope';
    END IF;
    SELECT l.* INTO v_receipt FROM public.wallet_ledger l
    JOIN public.organization_wallets w ON w.id = l.wallet_id
    WHERE w.organization_id = p_organization_id
      AND l.idempotency_key = 'ivisit:payout:request:' || p_request_id::TEXT
      AND l.metadata->>'source' = 'organization-payout';
    IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Payout receipt unavailable'); END IF;
    RETURN jsonb_build_object('success', true, 'request_id', p_request_id,
        'payout_id', v_receipt.external_reference, 'amount', -v_receipt.amount,
        'currency', v_receipt.metadata->>'currency', 'status', v_receipt.metadata->>'status',
        'created_at', v_receipt.created_at,
        'reconciliation_required', v_receipt.metadata->>'status' = 'pending' AND v_receipt.external_reference IS NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;$ddl$;
EXECUTE $ddl$CREATE OR REPLACE FUNCTION public.apply_stripe_payout_paid(
    p_payout_id TEXT,
    p_stripe_account_id TEXT,
    p_amount NUMERIC,
    p_provider_response JSONB DEFAULT '{}'::JSONB
)
RETURNS JSONB AS $$
DECLARE
    v_claims JSONB := COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::JSONB;
    v_is_service_role BOOLEAN := COALESCE(v_claims->>'role', '') = 'service_role';
    v_payout_id TEXT := NULLIF(BTRIM(COALESCE(p_payout_id, '')), '');
    v_account_id TEXT := NULLIF(BTRIM(COALESCE(p_stripe_account_id, '')), '');
    v_amount NUMERIC := ROUND(COALESCE(p_amount, 0), 2);
    v_organization_id UUID;
    v_wallet_id UUID;
    v_ledger_id UUID;
    v_existing_amount NUMERIC;
    v_existing_wallet_id UUID;
    v_ledger_key TEXT;
BEGIN
    IF NOT v_is_service_role THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    IF v_payout_id IS NULL OR v_amount <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'Valid payout id and amount are required');
    END IF;


    -- A manual organization payout already reserved/debited its wallet. Finalize that same
    -- ledger claim instead of debiting again. Existing automatic/platform payouts use legacy settlement.
    IF p_provider_response #>> '{metadata,ivisit_payout_request_id}' IS NOT NULL THEN
        RETURN public.apply_organization_payout_state(
            (p_provider_response #>> '{metadata,ivisit_payout_request_id}')::UUID,
            v_payout_id, v_account_id, v_amount, p_provider_response->>'currency', 'paid');
    END IF;

    IF v_account_id IS NOT NULL THEN
        SELECT organization.id, wallet.id
        INTO v_organization_id, v_wallet_id
        FROM public.organizations organization
        JOIN public.organization_wallets wallet
          ON wallet.organization_id = organization.id
        WHERE organization.stripe_account_id = v_account_id
        ORDER BY organization.id
        LIMIT 1
        FOR UPDATE OF wallet;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'error', 'Stripe payout organization wallet not found');
        END IF;
    ELSE
        SELECT wallet.id
        INTO v_wallet_id
        FROM public.ivisit_main_wallet wallet
        ORDER BY wallet.id
        LIMIT 1
        FOR UPDATE;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'error', 'Platform payout wallet not found');
        END IF;
    END IF;

    -- Never debit a known reservation twice if a malformed provider receipt omits metadata.
    IF EXISTS (SELECT 1 FROM public.wallet_ledger l WHERE l.wallet_id = v_wallet_id
        AND l.external_reference = v_payout_id
        AND l.metadata->>'source' = 'organization-payout') THEN
        RAISE EXCEPTION 'Reserved payout receipt metadata missing';
    END IF;

    SELECT ledger.id, ledger.amount
    INTO v_ledger_id, v_existing_amount
    FROM public.wallet_ledger ledger
    WHERE ledger.wallet_id = v_wallet_id
      AND ledger.external_reference = v_payout_id
      AND ledger.transaction_type = 'payout'
    ORDER BY ledger.created_at
    LIMIT 1;

    IF FOUND THEN
        IF v_existing_amount IS DISTINCT FROM -v_amount THEN
            RETURN jsonb_build_object('success', false, 'error', 'Stripe payout receipt amount mismatch');
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'already_processed', true,
            'ledger_id', v_ledger_id,
            'wallet_id', v_wallet_id
        );
    END IF;

    v_ledger_key := 'stripe:payout:' || COALESCE(v_account_id, 'platform') || ':' || v_payout_id;

    INSERT INTO public.wallet_ledger (
        wallet_id,
        amount,
        transaction_type,
        description,
        external_reference,
        idempotency_key,
        metadata,
        created_at
    )
    VALUES (
        v_wallet_id,
        -v_amount,
        'payout',
        CASE
            WHEN v_account_id IS NULL THEN 'Platform Payout ' || v_payout_id || ' to bank'
            ELSE 'Payout ' || v_payout_id || ' to bank'
        END,
        v_payout_id,
        v_ledger_key,
        jsonb_build_object(
            'source', 'stripe-webhook',
            'stripe_account_id', v_account_id,
            'stripe_payout', COALESCE(p_provider_response, '{}'::JSONB)
        ),
        NOW()
    )
    ON CONFLICT (idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING
    RETURNING id INTO v_ledger_id;

    IF v_ledger_id IS NULL THEN
        SELECT ledger.id, ledger.amount, ledger.wallet_id
        INTO v_ledger_id, v_existing_amount, v_existing_wallet_id
        FROM public.wallet_ledger ledger
        WHERE ledger.idempotency_key = v_ledger_key;

        IF NOT FOUND
           OR v_existing_amount IS DISTINCT FROM -v_amount
           OR v_existing_wallet_id IS DISTINCT FROM v_wallet_id THEN
            RETURN jsonb_build_object('success', false, 'error', 'Stripe payout idempotency conflict');
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'already_processed', true,
            'ledger_id', v_ledger_id,
            'wallet_id', v_wallet_id
        );
    END IF;

    IF v_account_id IS NOT NULL THEN
        UPDATE public.organization_wallets
        SET balance = COALESCE(balance, 0) - v_amount,
            updated_at = NOW()
        WHERE id = v_wallet_id;
    ELSE
        UPDATE public.ivisit_main_wallet
        SET balance = COALESCE(balance, 0) - v_amount,
            last_updated = NOW()
        WHERE id = v_wallet_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'already_processed', false,
        'organization_id', v_organization_id,
        'ledger_id', v_ledger_id,
        'wallet_id', v_wallet_id
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp;$ddl$;
REVOKE ALL ON FUNCTION public.reserve_organization_payout(UUID,UUID,UUID,NUMERIC,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_organization_payout(UUID,UUID,UUID,NUMERIC,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.apply_organization_payout_state(UUID,TEXT,TEXT,NUMERIC,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.apply_organization_payout_state(UUID,TEXT,TEXT,NUMERIC,TEXT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.get_organization_payout_receipt(UUID,UUID) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_organization_payout_receipt(UUID,UUID) TO authenticated;
INSERT INTO auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change_token_new,is_sso_user)
SELECT z,'00000000-0000-0000-0000-000000000000','authenticated','authenticated',z::text||'@example.invalid','',now(),'{}','{}',now(),now(),'','','',false FROM unnest(ARRAY[aa,bb,patient]) z;
INSERT INTO public.organizations(id,name,organization_type,verification_status,is_active,stripe_account_id) VALUES(org,'Disposable payout proof '||org,'hospital','verified',true,'acct_synthetic_3e1ba2f049cc4424a542522e8297f3b9'),(other_org,'Disposable payout proof '||other_org,'hospital','verified',true,'acct_synthetic_6c69d68a686c4ff0bfcad89b17cc356f');
UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=org WHERE id=aa;
UPDATE public.profiles SET role='org_admin',onboarding_status='complete',organization_id=other_org WHERE id=bb;
UPDATE public.organization_wallets SET balance=100,currency='USD' WHERE organization_id=org RETURNING id INTO w;
IF NOT (w IS NOT NULL) THEN RAISE EXCEPTION 'test wallet not created'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','e452ab13-8be6-41b8-9917-ba43db6b5950')::text,true); PERFORM set_config('request.jwt.claim.sub','e452ab13-8be6-41b8-9917-ba43db6b5950',true);
BEGIN PERFORM public.reserve_organization_payout(aa,org,r_id,70,'USD'); RAISE EXCEPTION 'client reserve allowed'; EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%Unauthorized%' THEN RAISE; END IF; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','service_role','sub','e452ab13-8be6-41b8-9917-ba43db6b5950')::text,true); PERFORM set_config('request.jwt.claim.sub','e452ab13-8be6-41b8-9917-ba43db6b5950',true);
BEGIN PERFORM public.reserve_organization_payout(bb,org,r_id,70,'USD'); RAISE EXCEPTION 'foreign reserve allowed'; EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%Unauthorized payout scope%' THEN RAISE; END IF; END;
first:=public.reserve_organization_payout(aa,org,r_id,70,'USD');
IF NOT ((first->>'should_send')::boolean AND first->>'status'='pending' AND (SELECT balance=30 FROM public.organization_wallets WHERE id=w)) THEN RAISE EXCEPTION 'reservation mismatch'; END IF;
replay:=public.reserve_organization_payout(aa,org,r_id,70,'USD');
IF NOT (first->>'ledger_id'=replay->>'ledger_id' AND (SELECT balance=30 FROM public.organization_wallets WHERE id=w)) THEN RAISE EXCEPTION 'double reserve'; END IF;
BEGIN PERFORM public.reserve_organization_payout(aa,org,r2,31,'USD'); RAISE EXCEPTION 'overspend allowed'; EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%Insufficient wallet balance%' THEN RAISE; END IF; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','e452ab13-8be6-41b8-9917-ba43db6b5950')::text,true); PERFORM set_config('request.jwt.claim.sub','e452ab13-8be6-41b8-9917-ba43db6b5950',true);
result:=public.get_organization_payout_receipt(org,r_id);
IF NOT (result->>'status'='pending') THEN RAISE EXCEPTION 'owner receipt missing'; END IF;
PERFORM set_config('request.jwt.claims',json_build_object('role','authenticated','sub','f567e7b4-6e8b-4666-b6a3-c5ccf4f9f9a0')::text,true); PERFORM set_config('request.jwt.claim.sub','f567e7b4-6e8b-4666-b6a3-c5ccf4f9f9a0',true);
BEGIN PERFORM public.get_organization_payout_receipt(org,r_id); RAISE EXCEPTION 'foreign receipt allowed'; EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%Unauthorized payout scope%' THEN RAISE; END IF; END;
PERFORM set_config('request.jwt.claims',json_build_object('role','service_role','sub','e452ab13-8be6-41b8-9917-ba43db6b5950')::text,true); PERFORM set_config('request.jwt.claim.sub','e452ab13-8be6-41b8-9917-ba43db6b5950',true);
PERFORM public.apply_organization_payout_state(r_id,'po_synthetic_ad3a8e5ba43941f486d380bc9ef39f0f','acct_synthetic_3e1ba2f049cc4424a542522e8297f3b9',70,'usd','pending');
result:=public.apply_stripe_payout_paid('po_synthetic_ad3a8e5ba43941f486d380bc9ef39f0f','acct_synthetic_3e1ba2f049cc4424a542522e8297f3b9',70,jsonb_build_object('currency','usd','metadata',jsonb_build_object('ivisit_payout_request_id',r_id)));
IF NOT (result->>'status'='paid' AND (SELECT balance=30 FROM public.organization_wallets WHERE id=w)) THEN RAISE EXCEPTION 'paid double debit'; END IF;
result:=public.apply_stripe_payout_paid('po_synthetic_ad3a8e5ba43941f486d380bc9ef39f0f','acct_synthetic_3e1ba2f049cc4424a542522e8297f3b9',70,jsonb_build_object('currency','usd','metadata',jsonb_build_object('ivisit_payout_request_id',r_id)));
IF NOT ((result->>'already_processed')::boolean AND (SELECT balance=30 FROM public.organization_wallets WHERE id=w)) THEN RAISE EXCEPTION 'paid replay mismatch'; END IF;
result:=public.apply_organization_payout_state(r_id,'po_synthetic_ad3a8e5ba43941f486d380bc9ef39f0f','acct_synthetic_3e1ba2f049cc4424a542522e8297f3b9',70,'usd','failed');
IF NOT (result->>'status'='failed' AND (SELECT balance=100 FROM public.organization_wallets WHERE id=w)) THEN RAISE EXCEPTION 'failed reversal missing'; END IF;
result:=public.apply_organization_payout_state(r_id,'po_synthetic_ad3a8e5ba43941f486d380bc9ef39f0f','acct_synthetic_3e1ba2f049cc4424a542522e8297f3b9',70,'usd','failed');
IF NOT ((result->>'already_processed')::boolean AND (SELECT balance=100 FROM public.organization_wallets WHERE id=w)) THEN RAISE EXCEPTION 'double reversal'; END IF;
IF NOT (NOT has_function_privilege('authenticated','public.reserve_organization_payout(uuid,uuid,uuid,numeric,text)','EXECUTE') AND has_function_privilege('service_role','public.reserve_organization_payout(uuid,uuid,uuid,numeric,text)','EXECUTE')) THEN RAISE EXCEPTION 'reservation ACL wrong'; END IF;
RAISE EXCEPTION 'IVISIT_PAYOUT_HOSTED_ROLLBACK_PASS';
END $proof$;