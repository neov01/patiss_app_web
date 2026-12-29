-- supabase/tests/cash_outflows.test.sql
-- BASE DE TEST UNIQUEMENT. Dans UNE transaction, exécuter à la suite :
--   BEGIN;
--   fixtures/sorties_caisse_schema.sql
--   migrations/20261229210000_cash_outflows.sql
--   ce fichier (qui se termine par ROLLBACK : rien n'est conservé)
-- Succès = le résultat « TOUS LES TESTS OK ».
CREATE FUNCTION pg_temp.agir_comme(p_user UUID) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', p_user, 'role', 'authenticated')::text, true);
END $$;
CREATE FUNCTION pg_temp.verifier(p_ok BOOLEAN, p_label TEXT) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'ECHEC : %', p_label; END IF; END $$;
CREATE FUNCTION pg_temp.refuse(p_sql TEXT, p_label TEXT) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN RETURN; END;
  RAISE EXCEPTION 'ECHEC (aurait dû être refusé) : %', p_label;
END $$;
CREATE FUNCTION pg_temp.ca() RETURNS NUMERIC LANGUAGE sql AS $$
  SELECT (public.get_daily_metrics('c0000000-0000-4000-8000-000000000001', now()::date)->>'ca_encaisse')::numeric $$;
CREATE FUNCTION pg_temp.sorties() RETURNS NUMERIC LANGUAGE sql AS $$
  SELECT COALESCE(sum(amount), 0) FROM public.cash_outflows
  WHERE sales_session_id = 'c0000000-0000-4000-8000-000000000021' $$;

INSERT INTO public.organizations (id, name, weekly_expense_budget) VALUES
  ('c0000000-0000-4000-8000-000000000001', 'Test A', 150000),
  ('c0000000-0000-4000-8000-000000000002', 'Test B', 150000);
INSERT INTO public.profiles (id, organization_id, full_name, role_slug, is_active) VALUES
  ('c0000000-0000-4000-8000-000000000011', 'c0000000-0000-4000-8000-000000000001', 'Vendeur A', 'vendeur', true),
  ('c0000000-0000-4000-8000-000000000012', 'c0000000-0000-4000-8000-000000000002', 'Vendeur B', 'vendeur', true),
  ('c0000000-0000-4000-8000-000000000013', 'c0000000-0000-4000-8000-000000000001', 'Patissier A', 'patissier', true);
INSERT INTO public.sales_sessions (id, organization_id, status, opened_at) VALUES
  ('c0000000-0000-4000-8000-000000000021', 'c0000000-0000-4000-8000-000000000001', 'open', now() - interval '3 hours');
INSERT INTO public.expense_cycles (id, organization_id, start_date, end_date, initial_budget, total_allocated, total_spent, current_balance) VALUES
  ('c0000000-0000-4000-8000-000000000031', 'c0000000-0000-4000-8000-000000000001',
   now() - interval '6 days', now() + interval '1 minute', 150000, 150000, 100000, 50000);
INSERT INTO public.transactions (organization_id, client_name, amount, payment_method, payment_details, label_type) VALUES
  ('c0000000-0000-4000-8000-000000000001', 'Client', 200000, 'cash', '{"Espèces":200000}', 'VENTE_DIRECTE');

DO $$
DECLARE
  a CONSTANT UUID := 'c0000000-0000-4000-8000-000000000001';
  v_cycle CONSTANT UUID := 'c0000000-0000-4000-8000-000000000031';
  vendeur CONSTANT UUID := 'c0000000-0000-4000-8000-000000000011';
  r JSONB; n INTEGER;
BEGIN
  PERFORM pg_temp.agir_comme(vendeur);
  PERFORM pg_temp.verifier(pg_temp.ca() = 200000, 'CA de départ');

  -- Rallonge prise dans la caisse
  r := public.record_top_up_atomic(a, v_cycle, 15000, 'Sucre', 'caisse_du_jour', vendeur);
  PERFORM pg_temp.verifier((r->>'current_balance')::numeric = 65000, 'rallonge : enveloppe créditée');
  PERFORM pg_temp.verifier(pg_temp.sorties() = 15000, 'rallonge : tiroir diminué');
  PERFORM pg_temp.verifier(pg_temp.ca() = 200000, 'rallonge : CA inchangé');
  PERFORM pg_temp.verifier((SELECT o.kind = 'rallonge' AND o.created_by = vendeur AND o.organization_id = a AND t.sales_session_id = o.sales_session_id
    FROM public.budget_top_ups t JOIN public.cash_outflows o ON o.id = t.cash_outflow_id
    WHERE t.id = (r->>'top_up_id')::uuid), 'rallonge : reliée à sa sortie');

  -- Apport externe : le tiroir ne bouge pas
  PERFORM public.record_top_up_atomic(a, v_cycle, 5000, 'Apport', 'apport_externe_gerant', vendeur);
  PERFORM pg_temp.verifier(pg_temp.sorties() = 15000, 'apport externe : tiroir inchangé');

  -- Refus : la rallonge n'est pas enregistrée à moitié
  PERFORM pg_temp.refuse(format('SELECT public.record_top_up_atomic(%L,%L,-10,''x'',''caisse_du_jour'',%L)', a, v_cycle, vendeur), 'montant négatif');
  PERFORM pg_temp.refuse(format('SELECT public.record_top_up_atomic(%L,%L,NULL,''x'',''caisse_du_jour'',%L)', a, v_cycle, vendeur), 'montant vide');
  PERFORM pg_temp.agir_comme('c0000000-0000-4000-8000-000000000012');
  PERFORM pg_temp.refuse(format('SELECT public.record_top_up_atomic(%L,%L,10,''x'',''caisse_du_jour'',NULL)', a, v_cycle), 'autre organisation');
  PERFORM pg_temp.agir_comme('c0000000-0000-4000-8000-000000000013');
  PERFORM pg_temp.refuse(format('SELECT public.weekly_expense_closing_atomic(%L,%L)', a, v_cycle), 'pâtissier');
  PERFORM pg_temp.agir_comme(vendeur);
  UPDATE public.sales_sessions SET status = 'closed' WHERE organization_id = a;
  PERFORM pg_temp.refuse(format('SELECT public.record_top_up_atomic(%L,%L,10,''x'',''caisse_du_jour'',%L)', a, v_cycle, vendeur), 'rallonge caisse fermée');
  PERFORM pg_temp.refuse(format('SELECT public.weekly_expense_closing_atomic(%L,%L)', a, v_cycle), 'bilan caisse fermée');
  UPDATE public.sales_sessions SET status = 'open' WHERE organization_id = a;
  PERFORM pg_temp.verifier(pg_temp.sorties() = 15000, 'refus : rien d''enregistré');

  -- Bilan : 150 000 - 70 000 = 80 000 à recharger
  r := public.weekly_expense_closing_atomic(a, v_cycle);
  PERFORM pg_temp.verifier((r->>'recharge_amount')::numeric = 80000, 'bilan : montant');
  PERFORM pg_temp.verifier(pg_temp.sorties() = 95000, 'bilan : tiroir diminué');
  PERFORM pg_temp.verifier(pg_temp.ca() = 200000, 'bilan : CA inchangé');
  PERFORM pg_temp.verifier((SELECT status = 'closed' AND recharge_amount = 80000
    AND closure_summary->>'recharge_cash_outflow_id' = r->>'cash_outflow_id'
    FROM public.expense_cycles WHERE id = v_cycle), 'bilan : semaine archivée');
  PERFORM pg_temp.verifier((SELECT current_balance = 150000 FROM public.expense_cycles
    WHERE id = (r->>'new_cycle_id')::uuid AND status = 'active'), 'bilan : nouvelle semaine');
  PERFORM pg_temp.refuse(format('SELECT public.weekly_expense_closing_atomic(%L,%L)', a, v_cycle), 'double bilan');

  -- Bilan sans recharge : aucune sortie
  UPDATE public.expense_cycles SET end_date = now() + interval '1 minute' WHERE id = (r->>'new_cycle_id')::uuid;
  r := public.weekly_expense_closing_atomic(a, (r->>'new_cycle_id')::uuid);
  PERFORM pg_temp.verifier(r->>'cash_outflow_id' IS NULL AND pg_temp.sorties() = 95000, 'bilan sans recharge');

  -- Aucune écriture dans les ventes
  SELECT count(*) INTO n FROM public.transactions WHERE organization_id = a;
  PERFORM pg_temp.verifier(n = 1, 'transactions intactes');
END $$;

-- Accès direct à la table
SET LOCAL ROLE authenticated;
DO $$
DECLARE ins CONSTANT TEXT := 'INSERT INTO public.cash_outflows (organization_id, sales_session_id, cycle_id, amount, kind, description)
  SELECT ''c0000000-0000-4000-8000-000000000001'', ''c0000000-0000-4000-8000-000000000021'', ''c0000000-0000-4000-8000-000000000031'', 1, ''rallonge'', ''x''';
BEGIN
  PERFORM set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000011', true);
  PERFORM set_config('request.jwt.claims', '{"sub":"c0000000-0000-4000-8000-000000000011","role":"authenticated"}', true);
  IF (SELECT count(*) FROM public.cash_outflows) <> 2 THEN RAISE EXCEPTION 'ECHEC : lecture de sa propre organisation'; END IF;
  BEGIN EXECUTE ins; RAISE EXCEPTION 'ECHEC : écriture directe'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM public.cash_outflows; RAISE EXCEPTION 'ECHEC : suppression directe'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000012', true);
  PERFORM set_config('request.jwt.claims', '{"sub":"c0000000-0000-4000-8000-000000000012","role":"authenticated"}', true);
  IF (SELECT count(*) FROM public.cash_outflows) <> 0 THEN RAISE EXCEPTION 'ECHEC : lecture d''une autre organisation'; END IF;
END $$;
SET LOCAL ROLE anon;
DO $$ BEGIN
  BEGIN PERFORM 1 FROM public.cash_outflows; RAISE EXCEPTION 'ECHEC : lecture anonyme'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;
SELECT 'TOUS LES TESTS OK' AS resultat;
ROLLBACK;
