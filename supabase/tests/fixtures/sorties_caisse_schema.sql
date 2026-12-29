-- supabase/tests/fixtures/sorties_caisse_schema.sql
-- BASE DE TEST UNIQUEMENT. Tables et helpers de la régie absents du schéma réduit.
-- À exécuter DANS la transaction du test (annulée à la fin), jamais seul.
CREATE TABLE public.expense_cycles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  start_date TIMESTAMPTZ NOT NULL, end_date TIMESTAMPTZ NOT NULL,
  initial_budget NUMERIC(12,2) NOT NULL, total_allocated NUMERIC(12,2) NOT NULL,
  total_spent NUMERIC(12,2) NOT NULL DEFAULT 0, current_balance NUMERIC(12,2) NOT NULL,
  status TEXT NOT NULL DEFAULT 'active', closed_at TIMESTAMPTZ, closed_by UUID,
  recharge_amount NUMERIC(12,2) DEFAULT 0, recharge_source TEXT, closure_summary JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX ON public.expense_cycles(organization_id) WHERE status = 'active';
CREATE TABLE public.budget_top_ups (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  cycle_id UUID NOT NULL REFERENCES public.expense_cycles(id) ON DELETE CASCADE,
  sales_session_id UUID, transaction_id UUID,
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  reason TEXT NOT NULL, source TEXT NOT NULL, created_by UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Copie de 20261108000000_weekly_expense_bilan.sql
CREATE FUNCTION public.assert_expense_actor(p_org_id UUID, p_user_id UUID, p_roles TEXT[])
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid UUID := auth.uid(); v_role TEXT; v_org UUID;
BEGIN
  IF v_uid IS NULL THEN
    IF COALESCE(auth.jwt() ->> 'role', '') = 'service_role' THEN RETURN p_user_id; END IF;
    RAISE EXCEPTION 'Non authentifié' USING ERRCODE = '28000';
  END IF;
  IF p_user_id IS NOT NULL AND p_user_id <> v_uid THEN
    RAISE EXCEPTION 'Acteur invalide' USING ERRCODE = '42501';
  END IF;
  SELECT role_slug, organization_id INTO v_role, v_org FROM public.profiles WHERE id = v_uid AND is_active = true;
  IF v_org IS NULL OR v_org <> p_org_id THEN
    RAISE EXCEPTION 'Accès refusé : organisation invalide' USING ERRCODE = '42501';
  END IF;
  IF v_role IS NULL OR NOT (v_role = ANY (p_roles)) THEN
    RAISE EXCEPTION 'Accès refusé' USING ERRCODE = '42501';
  END IF;
  RETURN v_uid;
END $$;
CREATE FUNCTION public.build_expense_cycle_summary(p_cycle_id UUID)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object('total_spent', total_spent) FROM public.expense_cycles WHERE id = p_cycle_id $$;

-- Copie de la définition de production (2026-12-29)
CREATE FUNCTION public.get_daily_metrics(p_org_id uuid, p_target_date date)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_ca numeric; v_va numeric;
BEGIN
  SELECT COALESCE(sum(amount), 0) INTO v_ca FROM public.transactions
  WHERE organization_id = p_org_id AND created_at::date = p_target_date AND deleted_at IS NULL;
  SELECT COALESCE(sum(total_amount), 0) INTO v_va FROM public.orders
  WHERE organization_id = p_org_id AND created_at::date = p_target_date AND deleted_at IS NULL;
  RETURN json_build_object('ca_encaisse', v_ca, 'volume_affaires', v_va);
END $$;
