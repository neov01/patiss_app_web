-- ============================================================
-- Migration inverse de 20261229202646_cash_outflows
-- ATTENTION : supprime l'historique des sorties de caisse et remet les
-- fonctions qui échouent dès qu'un montant est à prélever.
-- Avant d'exécuter : redéployer le code qui ne lit pas cash_outflows.
-- ============================================================

CREATE OR REPLACE FUNCTION public.weekly_expense_closing_atomic(
    p_org_id UUID,
    p_cycle_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_cycle RECORD;
    v_session_id UUID;
    v_budget NUMERIC;
    v_recharge NUMERIC;
    v_tx_id UUID := NULL;
    v_now TIMESTAMPTZ := NOW();
    v_new_start TIMESTAMPTZ;
    v_new_end TIMESTAMPTZ;
    v_new_cycle_id UUID;
BEGIN
    v_actor := public.assert_expense_actor(
        p_org_id, NULL, ARRAY['vendeur', 'gerant', 'super_admin']
    );

    -- 1. Verrouiller le cycle (empêche un double bilan)
    SELECT * INTO v_cycle
    FROM public.expense_cycles
    WHERE id = p_cycle_id AND organization_id = p_org_id AND status = 'active'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cette semaine est déjà clôturée ou introuvable. Rechargez la page.';
    END IF;

    -- 2. Le bilan se fait le dernier jour de la semaine (dimanche) ou après
    IF v_now < date_trunc('day', v_cycle.end_date) THEN
        RAISE EXCEPTION 'Le bilan de la semaine se fait le dimanche, à la clôture de caisse.';
    END IF;

    -- 3. La recharge est prélevée dans le tiroir : une caisse ouverte est requise
    SELECT id INTO v_session_id
    FROM public.sales_sessions
    WHERE organization_id = p_org_id AND status = 'open'
    LIMIT 1;

    IF v_session_id IS NULL THEN
        RAISE EXCEPTION 'Ouvrez la caisse pour faire le bilan de la semaine.';
    END IF;

    -- 4. Budget cible (jamais fourni par le client)
    SELECT COALESCE(weekly_expense_budget, 150000.00) INTO v_budget
    FROM public.organizations
    WHERE id = p_org_id;
    v_budget := COALESCE(v_budget, 150000.00);

    v_recharge := GREATEST(0, v_budget - v_cycle.current_balance);

    -- 5. Sortie d'espèces du tiroir (même format que les rallonges)
    IF v_recharge > 0 THEN
        INSERT INTO public.transactions (
            organization_id, order_id, client_name, amount,
            payment_method, payment_details, label_type, created_by
        ) VALUES (
            p_org_id,
            NULL,
            'Sortie caisse : Recharge enveloppe dépenses (semaine du '
                || to_char(v_cycle.start_date, 'DD/MM') || ')',
            -v_recharge,
            'Espèces',
            jsonb_build_object('Espèces', -v_recharge),
            'SORTIE_CAISSE',
            v_actor
        )
        RETURNING id INTO v_tx_id;
    END IF;

    -- 6. Clôturer la semaine
    UPDATE public.expense_cycles
    SET status = 'closed',
        closed_at = v_now,
        closed_by = v_actor,
        recharge_amount = v_recharge,
        recharge_source = 'ventes_hebdo',
        closure_summary = public.build_expense_cycle_summary(v_cycle.id)
            || jsonb_build_object(
                'closing_type', 'bilan_caisse',
                'closed_at', v_now,
                'closed_by', v_actor,
                'target_budget', v_budget,
                'recharge_transaction_id', v_tx_id,
                'sales_session_id', v_session_id
            ),
        updated_at = v_now
    WHERE id = v_cycle.id;

    -- 7. Ouvrir la semaine suivante (lundi qui suit la semaine clôturée)
    v_new_start := date_trunc('week', v_cycle.end_date) + INTERVAL '7 days';
    IF v_new_start + INTERVAL '7 days' <= v_now THEN
        v_new_start := date_trunc('week', v_now);
    END IF;
    v_new_end := v_new_start + INTERVAL '7 days' - INTERVAL '1 millisecond';

    INSERT INTO public.expense_cycles (
        organization_id, start_date, end_date,
        initial_budget, total_allocated, total_spent, current_balance, status
    ) VALUES (
        p_org_id, v_new_start, v_new_end,
        v_budget, v_budget, 0.00, v_budget, 'active'
    )
    RETURNING id INTO v_new_cycle_id;

    RETURN jsonb_build_object(
        'success', true,
        'closed_cycle_id', v_cycle.id,
        'recharge_amount', v_recharge,
        'recharge_transaction_id', v_tx_id,
        'sales_session_id', v_session_id,
        'new_cycle_id', v_new_cycle_id,
        'new_budget', v_budget
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_top_up_atomic(
    p_org_id UUID,
    p_cycle_id UUID,
    p_amount NUMERIC,
    p_reason TEXT,
    p_source TEXT,
    p_user_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor UUID;
    v_cycle RECORD;
    v_session RECORD;
    v_tx_id UUID := NULL;
    v_top_up_id UUID;
    v_new_allocated NUMERIC;
    v_new_balance NUMERIC;
BEGIN
    v_actor := public.assert_expense_actor(
        p_org_id, p_user_id, ARRAY['vendeur', 'gerant', 'super_admin']
    );

    IF p_amount <= 0 THEN
        RAISE EXCEPTION 'Le montant de la rallonge doit être strictement positif.';
    END IF;

    SELECT * INTO v_cycle
    FROM public.expense_cycles
    WHERE id = p_cycle_id AND organization_id = p_org_id AND status = 'active'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cycle de dépense actif introuvable.';
    END IF;

    IF p_source = 'caisse_du_jour' THEN
        SELECT * INTO v_session
        FROM public.sales_sessions
        WHERE organization_id = p_org_id AND status = 'open'
        LIMIT 1;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Aucune session de caisse ouverte pour prélever la rallonge.';
        END IF;

        INSERT INTO public.transactions (
            organization_id, order_id, client_name, amount,
            payment_method, payment_details, label_type, created_by
        ) VALUES (
            p_org_id, NULL, 'Sortie caisse : Rallonge menue dépense', -p_amount,
            'Espèces', jsonb_build_object('Espèces', -p_amount), 'SORTIE_CAISSE', v_actor
        )
        RETURNING id INTO v_tx_id;
    END IF;

    INSERT INTO public.budget_top_ups (
        organization_id, cycle_id, sales_session_id, transaction_id,
        amount, reason, source, created_by
    ) VALUES (
        p_org_id,
        p_cycle_id,
        CASE WHEN p_source = 'caisse_du_jour' THEN v_session.id ELSE NULL END,
        v_tx_id,
        p_amount,
        p_reason,
        p_source,
        v_actor
    )
    RETURNING id INTO v_top_up_id;

    v_new_allocated := v_cycle.total_allocated + p_amount;
    v_new_balance := v_cycle.current_balance + p_amount;

    UPDATE public.expense_cycles
    SET total_allocated = v_new_allocated,
        current_balance = v_new_balance,
        updated_at = NOW()
    WHERE id = p_cycle_id;

    RETURN jsonb_build_object(
        'success', true,
        'top_up_id', v_top_up_id,
        'transaction_id', v_tx_id,
        'total_allocated', v_new_allocated,
        'current_balance', v_new_balance
    );
END;
$$;

ALTER TABLE public.budget_top_ups DROP COLUMN cash_outflow_id;
DROP TABLE public.cash_outflows;
