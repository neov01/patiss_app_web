-- supabase/tests/remboursements_caisse.test.sql
-- BASE DE TEST UNIQUEMENT. Crée ses données puis annule tout.
-- Prérequis : schéma réduit (tables transactions, transaction_items, customers,
-- orders, sales_sessions, profiles) et migrations 20261229203033 et 20261229204927 appliquées.
-- Succès = le résultat final « TOUS LES TESTS OK ».
BEGIN;

-- La base de test n'a pas la RLS de production sur transactions : on la reproduit ici.
ALTER TABLE public.transactions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "transactions_insert" ON public.transactions;
CREATE POLICY "transactions_insert" ON public.transactions FOR INSERT
  WITH CHECK (public.is_super_admin() OR organization_id = public.get_user_organization_id());
DROP POLICY IF EXISTS "transactions_select" ON public.transactions;
CREATE POLICY "transactions_select" ON public.transactions FOR SELECT
  USING (public.is_super_admin() OR organization_id = public.get_user_organization_id());

CREATE FUNCTION pg_temp.agir_comme(p_user UUID) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', COALESCE(p_user::text, ''), true);
  PERFORM set_config('request.jwt.claims',
    CASE WHEN p_user IS NULL THEN '' ELSE jsonb_build_object('sub', p_user, 'role', 'authenticated')::text END, true);
END $$;

CREATE FUNCTION pg_temp.verifier(p_ok BOOLEAN, p_label TEXT) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'ECHEC : %', p_label; END IF;
END $$;

CREATE FUNCTION pg_temp.rembourser(
  p_tx UUID, p_amount NUMERIC, p_method TEXT DEFAULT 'Espèces',
  p_reason TEXT DEFAULT 'Produit abîmé', p_id UUID DEFAULT gen_random_uuid()
) RETURNS UUID LANGUAGE sql AS $$
  SELECT public.rembourser_transaction_atomic(p_id, p_tx, p_amount, p_method, p_reason);
$$;

-- Vérifie que l'instruction est refusée avec le code attendu.
CREATE FUNCTION pg_temp.refuse(p_code TEXT, p_label TEXT, p_sql TEXT) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_state TEXT := 'aucune erreur';
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    v_state := SQLSTATE;
  END;
  PERFORM pg_temp.verifier(v_state = p_code, p_label || ' (attendu ' || p_code || ', obtenu ' || v_state || ')');
END $$;

DO $$
DECLARE
  v_org UUID; v_autre_org UUID; v_u UUID; v_n NUMERIC; v_r UUID;
  v_gerant UUID := gen_random_uuid(); v_vendeur UUID := gen_random_uuid();
  v_inactif UUID := gen_random_uuid(); v_etranger UUID := gen_random_uuid();
  v_client UUID := gen_random_uuid();
  v_vente UUID := gen_random_uuid(); v_wave UUID := gen_random_uuid(); v_mtn UUID := gen_random_uuid();
  v_hist UUID := gen_random_uuid(); v_suppr UUID := gen_random_uuid();
  v_cmd_ok UUID := gen_random_uuid(); v_cmd_encours UUID := gen_random_uuid();
  v_tx_ok UUID := gen_random_uuid(); v_tx_encours UUID := gen_random_uuid();
  v_rejeu UUID := gen_random_uuid();
BEGIN
  SELECT id INTO v_org FROM public.organizations ORDER BY id LIMIT 1;
  SELECT id INTO v_autre_org FROM public.organizations WHERE id <> v_org ORDER BY id LIMIT 1;
  PERFORM pg_temp.verifier(v_autre_org IS NOT NULL, 'deux organisations nécessaires');

  FOREACH v_u IN ARRAY ARRAY[v_gerant, v_vendeur, v_inactif, v_etranger] LOOP
    INSERT INTO auth.users (id, email) VALUES (v_u, v_u || '@test.local');
  END LOOP;
  INSERT INTO public.profiles (id, organization_id, full_name, role_slug, is_active) VALUES
    (v_gerant, v_org, 'Gérant Test', 'gerant', true),
    (v_vendeur, v_org, 'Vendeur Test', 'vendeur', true),
    (v_inactif, v_org, 'Inactif Test', 'gerant', false),
    (v_etranger, v_autre_org, 'Autre Org', 'gerant', true)
  ON CONFLICT (id) DO UPDATE SET organization_id = EXCLUDED.organization_id,
    full_name = EXCLUDED.full_name, role_slug = EXCLUDED.role_slug, is_active = EXCLUDED.is_active;

  UPDATE public.sales_sessions SET status = 'closed' WHERE status = 'open' AND organization_id IN (v_org, v_autre_org);
  INSERT INTO public.sales_sessions (organization_id, status) VALUES (v_org, 'open'), (v_autre_org, 'open');
  INSERT INTO public.customers (id, organization_id, name, loyalty_points, lifetime_points)
  VALUES (v_client, v_org, 'Client Test', 20, 20);
  INSERT INTO public.orders (id, organization_id, customer_name, pickup_date, total_amount, status) VALUES
    (v_cmd_ok, v_org, 'Livrée', now(), 8000, 'delivered'),
    (v_cmd_encours, v_org, 'En cours', now(), 8000, 'confirmed');

  INSERT INTO public.transactions
    (id, organization_id, order_id, customer_id, client_name, amount, payment_method, payment_details, label_type, is_historical, deleted_at, created_at)
  VALUES
    -- vente d'un jour précédent : remboursable, dans la caisse d'aujourd'hui
    (v_vente, v_org, NULL, v_client, 'Vente vitrine', 10500, 'cash', '{"Espèces": 10500}', 'VENTE_DIRECTE', false, NULL, now() - interval '3 days'),
    (v_wave, v_org, NULL, NULL, 'Vente vitrine', 4000, 'wave', '{"Wave": 4000}', 'VENTE_DIRECTE', false, NULL, now()),
    (v_mtn, v_org, NULL, NULL, 'Vente vitrine', 4000, 'mobile_money', '{"MTN MOMO": 4000}', 'VENTE_DIRECTE', false, NULL, now()),
    (v_hist, v_org, NULL, NULL, 'Import', 4000, 'cash', '{}', 'SOLDE', true, NULL, now()),
    (v_suppr, v_org, NULL, NULL, 'Supprimée', 4000, 'cash', '{}', 'SOLDE', false, now(), now()),
    (v_tx_ok, v_org, v_cmd_ok, v_client, 'Livrée', 8000, 'wave', '{"wave": 8000}', 'SOLDE', false, NULL, now()),
    (v_tx_encours, v_org, v_cmd_encours, NULL, 'En cours', 3000, 'cash', '{"cash": 3000}', 'ACOMPTE', false, NULL, now());
  INSERT INTO public.transaction_items (transaction_id, name, quantity, unit_price) VALUES (v_vente, 'Cake', 1, 10500);

  -- 1. Droits
  PERFORM pg_temp.agir_comme(NULL);
  PERFORM pg_temp.refuse('PR001', 'non connecté', format('SELECT pg_temp.rembourser(%L, 1000)', v_vente));
  PERFORM pg_temp.agir_comme(v_vendeur);
  PERFORM pg_temp.refuse('PR001', 'vendeur', format('SELECT pg_temp.rembourser(%L, 1000)', v_vente));
  PERFORM pg_temp.agir_comme(v_inactif);
  PERFORM pg_temp.refuse('PR001', 'gérant inactif', format('SELECT pg_temp.rembourser(%L, 1000)', v_vente));
  PERFORM pg_temp.agir_comme(v_etranger);
  PERFORM pg_temp.refuse('PR007', 'autre pâtisserie', format('SELECT pg_temp.rembourser(%L, 1000)', v_vente));
  PERFORM pg_temp.verifier(NOT has_function_privilege('anon', 'public.rembourser_transaction_atomic(uuid,uuid,numeric,text,text,uuid)', 'EXECUTE'), 'anon sans droit');
  PERFORM pg_temp.agir_comme(v_gerant);

  -- 2. Saisie invalide
  PERFORM pg_temp.refuse('PR002', 'montant nul', format('SELECT pg_temp.rembourser(%L, 0)', v_vente));
  PERFORM pg_temp.refuse('PR002', 'montant négatif', format('SELECT pg_temp.rembourser(%L, -5)', v_vente));
  PERFORM pg_temp.refuse('PR002', 'montant NaN', format('SELECT pg_temp.rembourser(%L, ''NaN'')', v_vente));
  PERFORM pg_temp.refuse('PR003', 'moyen inconnu', format('SELECT pg_temp.rembourser(%L, 1000, ''Chèque'')', v_vente));
  PERFORM pg_temp.refuse('PR004', 'motif trop court', format('SELECT pg_temp.rembourser(%L, 1000, ''Wave'', ''  a '')', v_vente));

  -- 3. Remboursement partiel : enregistré, négatif, relié, avec motif
  v_r := pg_temp.rembourser(v_vente, 4000, 'Espèces', '  Produit abîmé ');
  PERFORM pg_temp.verifier(EXISTS (
    SELECT 1 FROM public.transactions WHERE id = v_r AND amount = -4000 AND label_type = 'REMBOURSEMENT'
      AND payment_method = 'cash' AND payment_details = '{"Espèces": -4000}'::jsonb
      AND refund_of_transaction_id = v_vente AND refund_reason = 'Produit abîmé'
      AND created_by = v_gerant AND customer_id = v_client AND created_at = now()
  ), 'remboursement partiel enregistré dans la caisse du jour');
  -- 10 500 = 10 points ; reste 6 500 = 6 points : 4 points retirés
  SELECT loyalty_points INTO v_n FROM public.customers WHERE id = v_client;
  PERFORM pg_temp.verifier(v_n = 16, 'points après remboursement partiel, obtenu ' || v_n);

  -- 4. Remboursements répétés : jamais plus que la vente
  PERFORM pg_temp.refuse('PR008', 'dépassement cumulé', format('SELECT pg_temp.rembourser(%L, 6501)', v_vente));
  PERFORM pg_temp.rembourser(v_vente, 6500, 'Wave');
  PERFORM pg_temp.refuse('PR008', 'vente déjà soldée', format('SELECT pg_temp.rembourser(%L, 1)', v_vente));
  SELECT sum(amount) INTO v_n FROM public.transactions WHERE v_vente IN (id, refund_of_transaction_id);
  PERFORM pg_temp.verifier(v_n = 0, 'vente entièrement remboursée, net ' || v_n);
  SELECT loyalty_points INTO v_n FROM public.customers WHERE id = v_client;
  PERFORM pg_temp.verifier(v_n = 10, 'points après remboursement total, obtenu ' || v_n);

  -- 5. Double envoi du même identifiant
  PERFORM pg_temp.rembourser(v_wave, 1000, 'Wave', 'Double clic', v_rejeu);
  PERFORM pg_temp.rembourser(v_wave, 1000, 'Wave', 'Double clic', v_rejeu);
  SELECT count(*) INTO v_n FROM public.transactions WHERE refund_of_transaction_id = v_wave;
  PERFORM pg_temp.verifier(v_n = 1, 'double envoi : un seul remboursement');
  PERFORM pg_temp.refuse('PR002', 'même identifiant, autre montant',
    format('SELECT pg_temp.rembourser(%L, 500, ''Wave'', ''Double clic'', %L)', v_wave, v_rejeu));

  -- 6. MTN
  v_r := pg_temp.rembourser(v_mtn, 4000, 'MTN MOMO');
  PERFORM pg_temp.verifier(EXISTS (SELECT 1 FROM public.transactions WHERE id = v_r
    AND payment_method = 'mobile_money' AND payment_details = '{"MTN MOMO": -4000}'::jsonb), 'MTN');

  -- 7. Ventes non remboursables
  PERFORM pg_temp.refuse('PR007', 'import historique', format('SELECT pg_temp.rembourser(%L, 1000)', v_hist));
  PERFORM pg_temp.refuse('PR007', 'vente supprimée', format('SELECT pg_temp.rembourser(%L, 1000)', v_suppr));
  PERFORM pg_temp.refuse('PR007', 'remboursement d''un remboursement', format('SELECT pg_temp.rembourser(%L, 1000)', v_rejeu));
  PERFORM pg_temp.refuse('PR006', 'commande en cours', format('SELECT pg_temp.rembourser(%L, 1000)', v_tx_encours));

  -- 8. Commande livrée : reliée à la commande ; pas de points, ce paiement n'en a pas crédité
  v_r := pg_temp.rembourser(v_tx_ok, 3000, 'Wave');
  PERFORM pg_temp.verifier((SELECT order_id FROM public.transactions WHERE id = v_r) = v_cmd_ok, 'commande reliée');
  SELECT loyalty_points INTO v_n FROM public.customers WHERE id = v_client;
  PERFORM pg_temp.verifier(v_n = 10, 'paiement sans points : inchangé, obtenu ' || v_n);

  -- 9. Vente remboursée protégée
  PERFORM pg_temp.refuse('PR009', 'montant sous le remboursé',
    format('UPDATE public.transactions SET amount = 2999 WHERE id = %L', v_tx_ok));
  UPDATE public.transactions SET amount = 3000 WHERE id = v_tx_ok;
  PERFORM pg_temp.refuse('PR009', 'remboursement modifié',
    format('UPDATE public.transactions SET amount = -1 WHERE id = %L', v_r));
  PERFORM pg_temp.refuse('23503', 'suppression d''une vente remboursée',
    format('DELETE FROM public.transactions WHERE id = %L', v_wave));
  -- la purge d'une commande supprime la vente et son remboursement ensemble
  DELETE FROM public.transactions WHERE order_id = v_cmd_ok;

  -- 10. RLS : la vente directe passe, le remboursement direct est refusé
  EXECUTE 'SET LOCAL ROLE authenticated';
  INSERT INTO public.transactions (organization_id, amount, payment_method, label_type)
  VALUES (v_org, 500, 'cash', 'VENTE_DIRECTE');
  PERFORM pg_temp.refuse('42501', 'insertion directe', format(
    'INSERT INTO public.transactions (organization_id, amount, payment_method, label_type, refund_of_transaction_id, refund_reason)
     VALUES (%L, -500, ''cash'', ''REMBOURSEMENT'', %L, ''contournement'')', v_org, v_wave));
  EXECUTE 'RESET ROLE';

  -- 11. Contraintes
  PERFORM pg_temp.refuse('23514', 'remboursement sans vente', format(
    'INSERT INTO public.transactions (organization_id, amount, payment_method, label_type) VALUES (%L, -500, ''cash'', ''REMBOURSEMENT'')', v_org));
  PERFORM pg_temp.refuse('23514', 'libellé inconnu', format(
    'INSERT INTO public.transactions (organization_id, amount, payment_method, label_type) VALUES (%L, 500, ''cash'', ''AUTRE'')', v_org));

  -- 12. Session kiosque : le serveur (service_role) transmet l'acteur, auth.uid() est NULL
  PERFORM pg_temp.agir_comme(NULL);
  EXECUTE 'SET LOCAL ROLE service_role';
  v_r := public.rembourser_transaction_atomic(gen_random_uuid(), v_wave, 200, 'Wave', 'Kiosque', v_gerant);
  PERFORM pg_temp.refuse('PR001', 'kiosque vendeur', format('SELECT public.rembourser_transaction_atomic(gen_random_uuid(), %L, 100, ''Wave'', ''Kiosque'', %L)', v_wave, v_vendeur));
  PERFORM pg_temp.refuse('PR001', 'kiosque inactif', format('SELECT public.rembourser_transaction_atomic(gen_random_uuid(), %L, 100, ''Wave'', ''Kiosque'', %L)', v_wave, v_inactif));
  PERFORM pg_temp.refuse('PR001', 'kiosque inconnu', format('SELECT public.rembourser_transaction_atomic(gen_random_uuid(), %L, 100, ''Wave'', ''Kiosque'', gen_random_uuid())', v_wave));
  PERFORM pg_temp.refuse('PR001', 'kiosque sans acteur', format('SELECT public.rembourser_transaction_atomic(gen_random_uuid(), %L, 100, ''Wave'', ''Kiosque'')', v_wave));
  PERFORM pg_temp.refuse('PR007', 'kiosque autre pâtisserie', format('SELECT public.rembourser_transaction_atomic(gen_random_uuid(), %L, 100, ''Wave'', ''Kiosque'', %L)', v_wave, v_etranger));
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.verifier((SELECT created_by = v_gerant AND amount = -200 FROM public.transactions WHERE id = v_r), 'kiosque : auteur enregistré');

  -- Un utilisateur connecté ne peut pas agir au nom d'un autre
  PERFORM pg_temp.agir_comme(v_vendeur);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM pg_temp.refuse('PR001', 'usurpation', format('SELECT public.rembourser_transaction_atomic(gen_random_uuid(), %L, 100, ''Wave'', ''Kiosque'', %L)', v_wave, v_gerant));
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.agir_comme(v_gerant);
  PERFORM public.rembourser_transaction_atomic(gen_random_uuid(), v_wave, 100, 'Wave', 'Son propre id', v_gerant);

  -- 13. Caisse fermée
  UPDATE public.sales_sessions SET status = 'closed' WHERE organization_id = v_org AND status = 'open';
  PERFORM pg_temp.refuse('PR005', 'caisse fermée', format('SELECT pg_temp.rembourser(%L, 100, ''Wave'')', v_wave));
END $$;

SELECT 'TOUS LES TESTS OK' AS resultat;
ROLLBACK;
