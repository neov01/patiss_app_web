-- supabase/tests/corriger_vente_rapide.test.sql
-- BASE DE TEST UNIQUEMENT. Crée ses données puis annule tout.
-- Succès = le résultat final « TOUS LES TESTS OK ».
BEGIN;

CREATE FUNCTION pg_temp.agir_comme(p_user UUID) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', COALESCE(p_user::text, ''), true);
  PERFORM set_config('request.jwt.claims',
    CASE WHEN p_user IS NULL THEN '' ELSE jsonb_build_object('sub', p_user, 'role', 'authenticated')::text END, true);
END $$;

CREATE FUNCTION pg_temp.corriger(
  p_tx UUID, p_details JSONB, p_items JSONB,
  p_reason TEXT DEFAULT 'Erreur de saisie', p_method TEXT DEFAULT 'Espèces'
) RETURNS TIMESTAMPTZ LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.corriger_vente_rapide_atomic(
    p_tx, (SELECT corrected_at FROM public.transactions WHERE id = p_tx),
    p_details, p_method, p_items, p_reason);
END $$;

CREATE FUNCTION pg_temp.verifier(p_ok BOOLEAN, p_label TEXT) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'ECHEC : %', p_label; END IF;
END $$;

-- Vérifie que la correction est refusée avec le code attendu.
CREATE FUNCTION pg_temp.refuse(
  p_code TEXT, p_label TEXT, p_tx UUID, p_details JSONB, p_items JSONB,
  p_reason TEXT DEFAULT 'Erreur de saisie'
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_state TEXT := 'aucune erreur';
BEGIN
  BEGIN
    PERFORM pg_temp.corriger(p_tx, p_details, p_items, p_reason);
  EXCEPTION WHEN OTHERS THEN
    v_state := SQLSTATE;
  END;
  PERFORM pg_temp.verifier(v_state = p_code, p_label || ' (attendu ' || p_code || ', obtenu ' || v_state || ')');
END $$;

DO $$
DECLARE
  v_org UUID; v_autre_org UUID;
  v_vendeur UUID := gen_random_uuid(); v_gerant UUID := gen_random_uuid();
  v_patissier UUID := gen_random_uuid(); v_inactif UUID := gen_random_uuid();
  v_etranger UUID := gen_random_uuid(); v_u UUID;
  v_session UUID := gen_random_uuid(); v_client UUID := gen_random_uuid();
  v_a UUID := gen_random_uuid(); v_b UUID := gen_random_uuid();
  v_sans_stock UUID := gen_random_uuid(); v_inactif_p UUID := gen_random_uuid();
  v_etranger_p UUID := gen_random_uuid();
  v_tx UUID := gen_random_uuid(); v_ligne UUID := gen_random_uuid();
  v_vieille UUID := gen_random_uuid(); v_hist UUID := gen_random_uuid();
  v_suppr UUID := gen_random_uuid(); v_liee UUID := gen_random_uuid();
  v_tete JSONB; v_n INTEGER; v_jeton TIMESTAMPTZ; v_state TEXT; v_t UUID;
BEGIN
  SELECT id INTO v_org FROM public.organizations ORDER BY id LIMIT 1;
  SELECT id INTO v_autre_org FROM public.organizations WHERE id <> v_org ORDER BY id LIMIT 1;
  PERFORM pg_temp.verifier(v_autre_org IS NOT NULL, 'deux organisations nécessaires');

  FOREACH v_u IN ARRAY ARRAY[v_vendeur, v_gerant, v_patissier, v_inactif, v_etranger] LOOP
    INSERT INTO auth.users (id, email) VALUES (v_u, v_u || '@test.local');
  END LOOP;
  INSERT INTO public.profiles (id, organization_id, full_name, role_slug, is_active) VALUES
    (v_vendeur, v_org, 'Vendeur Test', 'vendeur', true),
    (v_gerant, v_org, 'Gérant Test', 'gerant', true),
    (v_patissier, v_org, 'Pâtissier Test', 'patissier', true),
    (v_inactif, v_org, 'Inactif Test', 'vendeur', false),
    (v_etranger, v_autre_org, 'Autre Org', 'gerant', true)
  ON CONFLICT (id) DO UPDATE SET organization_id = EXCLUDED.organization_id,
    full_name = EXCLUDED.full_name, role_slug = EXCLUDED.role_slug, is_active = EXCLUDED.is_active;

  UPDATE public.sales_sessions SET status = 'closed' WHERE status = 'open' AND organization_id IN (v_org, v_autre_org);
  INSERT INTO public.sales_sessions (id, organization_id, status, opened_at)
  VALUES (v_session, v_org, 'open', now() - interval '2 hours'),
         (gen_random_uuid(), v_autre_org, 'open', now() - interval '2 hours');

  INSERT INTO public.customers (id, organization_id, name, loyalty_points, lifetime_points)
  VALUES (v_client, v_org, 'Client Test', 10, 10);
  INSERT INTO public.products (id, organization_id, name, category, type, selling_price, track_stock, current_stock, is_active) VALUES
    (v_a, v_org, 'Cake A', 'Gâteaux', 'maison', 11000, true, 5, true),
    (v_b, v_org, 'Cake B', 'Gâteaux', 'maison', 12000, true, 2, true),
    (v_sans_stock, v_org, 'Bougie', 'Autres', 'revente', 2000, false, 0, true),
    (v_inactif_p, v_org, 'Retiré', 'Autres', 'maison', 1000, false, 0, false),
    (v_etranger_p, v_autre_org, 'Étranger', 'Autres', 'maison', 1000, false, 0, true);

  -- Cake A vendu 10 000 alors que le catalogue est passé à 11 000.
  INSERT INTO public.transactions (id, organization_id, customer_id, client_name, amount, payment_method, payment_details, label_type, created_by, created_at)
  VALUES (v_tx, v_org, v_client, 'Vente vitrine', 10000, 'cash', '{"Espèces": 10000}', 'VENTE_DIRECTE', v_vendeur, now() - interval '1 hour');
  INSERT INTO public.transaction_items (id, transaction_id, product_id, name, quantity, unit_price)
  VALUES (v_ligne, v_tx, v_a, 'Cake A', 1, 10000);
  v_tete := jsonb_build_array(jsonb_build_object('item_id', v_ligne, 'quantity', 1));

  PERFORM pg_temp.agir_comme(v_vendeur);

  -- 1. Aucun changement
  PERFORM pg_temp.refuse('PC007', 'aucun changement', v_tx, '{"Espèces": 10000}', v_tete);

  -- 2. Paiement seul
  PERFORM pg_temp.corriger(v_tx, '{"Wave": 10000}', v_tete);
  PERFORM pg_temp.verifier((SELECT payment_method = 'wave' AND payment_details = '{"Wave": 10000}'::jsonb
    AND amount = 10000 AND corrected_at IS NOT NULL AND created_by = v_vendeur FROM public.transactions WHERE id = v_tx), 'paiement seul');
  PERFORM pg_temp.verifier((SELECT current_stock = 5 FROM public.products WHERE id = v_a), 'paiement seul : stock intact');
  PERFORM pg_temp.verifier((SELECT session_id = v_session AND corrected_by = v_vendeur AND corrected_by_name = 'Vendeur Test'
    AND before_snapshot->>'payment_method' = 'cash' AND after_snapshot->>'payment_method' = 'wave'
    FROM public.vente_rapide_corrections WHERE transaction_id = v_tx), 'historique');

  -- 3. Paiement mixte, stocké comme à l'encaissement
  PERFORM pg_temp.corriger(v_tx, '{"Wave": 4000, "Espèces": 6000}', v_tete);
  PERFORM pg_temp.verifier((SELECT payment_method = 'cash' AND payment_details = '{"Wave": 4000, "Espèces": 6000}'::jsonb
    FROM public.transactions WHERE id = v_tx), 'paiement mixte');

  -- 4. Quantité : le prix de vente d'origine est conservé, les points suivent
  PERFORM pg_temp.corriger(v_tx, '{"Wave": 20000}', jsonb_build_array(jsonb_build_object('item_id', v_ligne, 'quantity', 2)));
  PERFORM pg_temp.verifier((SELECT amount = 20000 FROM public.transactions WHERE id = v_tx), 'quantité : total');
  PERFORM pg_temp.verifier((SELECT current_stock = 4 FROM public.products WHERE id = v_a), 'quantité : stock');
  PERFORM pg_temp.verifier((SELECT loyalty_points = 20 AND lifetime_points = 20 FROM public.customers WHERE id = v_client), 'points en hausse');

  -- 5. Stock insuffisant : rien ne bouge
  PERFORM pg_temp.refuse('PC003', 'stock insuffisant', v_tx, '{"Wave": 36000}',
    jsonb_build_array(jsonb_build_object('product_id', v_b, 'quantity', 3)));
  PERFORM pg_temp.verifier((SELECT count(*) = 1 FROM public.transaction_items WHERE transaction_id = v_tx AND id = v_ligne AND quantity = 2), 'refus : lignes intactes');
  PERFORM pg_temp.verifier((SELECT current_stock = 4 FROM public.products WHERE id = v_a), 'refus : stock A intact');
  PERFORM pg_temp.verifier((SELECT current_stock = 2 FROM public.products WHERE id = v_b), 'refus : stock B intact');

  -- 6. Remplacement de produit et ajout d'un produit sans suivi de stock
  PERFORM pg_temp.corriger(v_tx, '{"Orange Money": 14000}', jsonb_build_array(
    jsonb_build_object('product_id', v_b, 'quantity', 1), jsonb_build_object('product_id', v_sans_stock, 'quantity', 1)));
  PERFORM pg_temp.verifier((SELECT amount = 14000 AND payment_method = 'orange_money' FROM public.transactions WHERE id = v_tx), 'remplacement : total catalogue');
  PERFORM pg_temp.verifier((SELECT current_stock = 6 FROM public.products WHERE id = v_a), 'remplacement : A revenu');
  PERFORM pg_temp.verifier((SELECT current_stock = 1 FROM public.products WHERE id = v_b), 'remplacement : B sorti');
  PERFORM pg_temp.verifier((SELECT current_stock = 0 FROM public.products WHERE id = v_sans_stock), 'sans suivi : stock inchangé');
  PERFORM pg_temp.verifier((SELECT loyalty_points = 14 FROM public.customers WHERE id = v_client), 'points en baisse');

  -- 7. Saisies invalides
  v_tete := jsonb_build_array(jsonb_build_object('product_id', v_b, 'quantity', 1));
  PERFORM pg_temp.refuse('PC004', 'répartition différente du total', v_tx, '{"Wave": 1}', v_tete);
  PERFORM pg_temp.refuse('PC004', 'moyen inconnu', v_tx, '{"Chèque": 12000}', v_tete);
  PERFORM pg_temp.refuse('PC004', 'montant négatif', v_tx, '{"Wave": 13000, "Espèces": -1000}', v_tete);
  PERFORM pg_temp.refuse('PC005', 'aucune ligne', v_tx, '{}', '[]');
  PERFORM pg_temp.refuse('PC005', 'quantité nulle', v_tx, '{}', jsonb_build_array(jsonb_build_object('product_id', v_b, 'quantity', 0)));
  PERFORM pg_temp.refuse('PC005', 'produit inactif', v_tx, '{"Wave": 1000}', jsonb_build_array(jsonb_build_object('product_id', v_inactif_p, 'quantity', 1)));
  PERFORM pg_temp.refuse('PC005', 'produit étranger', v_tx, '{"Wave": 1000}', jsonb_build_array(jsonb_build_object('product_id', v_etranger_p, 'quantity', 1)));
  PERFORM pg_temp.refuse('PC005', 'ligne étrangère', v_tx, '{"Wave": 1000}', jsonb_build_array(jsonb_build_object('item_id', gen_random_uuid(), 'quantity', 1)));
  SELECT jsonb_build_object('item_id', id, 'quantity', 1) INTO v_tete FROM public.transaction_items WHERE transaction_id = v_tx AND product_id = v_b;
  PERFORM pg_temp.refuse('PC005', 'ligne en double', v_tx, '{"Wave": 24000}', jsonb_build_array(v_tete, v_tete));
  PERFORM pg_temp.refuse('PC005', 'motif trop court', v_tx, '{"Wave": 12000}', jsonb_build_array(v_tete), '  x  ');

  -- 8. Jeton périmé
  v_state := 'aucune erreur';
  BEGIN
    PERFORM public.corriger_vente_rapide_atomic(v_tx, NULL, '{"Wave": 12000}', 'Wave', jsonb_build_array(v_tete), 'Erreur de saisie');
  EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
  PERFORM pg_temp.verifier(v_state = 'PC002', 'jeton périmé : ' || v_state);

  -- 9. Ventes non corrigeables
  INSERT INTO public.transactions (id, organization_id, amount, client_name, payment_method, payment_details, label_type, created_at, is_historical, deleted_at) VALUES
    (v_vieille, v_org, 12000, 'x', 'cash', '{"Espèces": 12000}', 'VENTE_DIRECTE', now() - interval '3 hours', false, NULL),
    (v_hist, v_org, 12000, 'x', 'cash', '{"Espèces": 12000}', 'VENTE_DIRECTE', now(), true, NULL),
    (v_suppr, v_org, 12000, 'x', 'cash', '{"Espèces": 12000}', 'VENTE_DIRECTE', now(), false, now()),
    (v_liee, v_org, 12000, 'x', 'cash', '{"Espèces": 12000}', 'SOLDE', now(), false, NULL);
  v_tete := jsonb_build_array(jsonb_build_object('product_id', v_b, 'quantity', 1));
  PERFORM pg_temp.agir_comme(v_gerant);
  PERFORM pg_temp.refuse('PC001', 'vente avant la session, même gérant', v_vieille, '{"Wave": 12000}', v_tete);
  FOREACH v_t IN ARRAY ARRAY[v_hist, v_suppr, v_liee] LOOP
    PERFORM pg_temp.refuse('PC006', 'vente exclue', v_t, '{"Wave": 12000}', v_tete);
  END LOOP;

  -- 10. Droits
  PERFORM pg_temp.agir_comme(v_patissier);
  PERFORM pg_temp.refuse('PC008', 'pâtissier', v_tx, '{"Wave": 12000}', v_tete);
  PERFORM pg_temp.agir_comme(v_inactif);
  PERFORM pg_temp.refuse('PC008', 'profil inactif', v_tx, '{"Wave": 12000}', v_tete);
  PERFORM pg_temp.agir_comme(NULL);
  PERFORM pg_temp.refuse('PC008', 'non authentifié', v_tx, '{"Wave": 12000}', v_tete);
  PERFORM pg_temp.agir_comme(v_etranger);
  PERFORM pg_temp.refuse('PC006', 'autre organisation', v_tx, '{"Wave": 12000}', v_tete);
  PERFORM pg_temp.verifier(NOT has_function_privilege('anon',
    'public.corriger_vente_rapide_atomic(uuid,timestamptz,jsonb,text,jsonb,text,uuid)', 'EXECUTE'), 'anon ne peut pas exécuter');
  PERFORM pg_temp.verifier(has_function_privilege('authenticated',
    'public.corriger_vente_rapide_atomic(uuid,timestamptz,jsonb,text,jsonb,text,uuid)', 'EXECUTE'), 'authenticated peut exécuter');
  PERFORM pg_temp.verifier(NOT has_function_privilege('authenticated', 'public.vente_rapide_snapshot(uuid)', 'EXECUTE'), 'fonction interne fermée');
  PERFORM pg_temp.verifier(NOT has_table_privilege('authenticated', 'public.vente_rapide_corrections', 'INSERT,UPDATE,DELETE'), 'historique non modifiable');

  -- 11. Lecture de l'historique (RLS)
  PERFORM pg_temp.agir_comme(v_vendeur);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT count(*) INTO v_n FROM public.vente_rapide_corrections;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.verifier(v_n = 0, 'vendeur : historique invisible');
  PERFORM pg_temp.agir_comme(v_gerant);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT count(*) INTO v_n FROM public.vente_rapide_corrections;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.verifier(v_n = 4, 'gérant : quatre corrections, obtenu ' || v_n);
  PERFORM pg_temp.agir_comme(v_etranger);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT count(*) INTO v_n FROM public.vente_rapide_corrections;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.verifier(v_n = 0, 'autre organisation : historique invisible');

  -- 11 bis. Session kiosque : pas de compte Supabase, l'acteur vient du serveur
  SELECT jsonb_agg(jsonb_build_object('item_id', id, 'quantity', quantity)) INTO v_tete FROM public.transaction_items WHERE transaction_id = v_tx;
  SELECT corrected_at INTO v_jeton FROM public.transactions WHERE id = v_tx;
  FOREACH v_t IN ARRAY ARRAY[v_patissier, v_inactif, gen_random_uuid()] LOOP
    PERFORM pg_temp.agir_comme(NULL);
    v_state := 'aucune erreur';
    BEGIN
      PERFORM public.corriger_vente_rapide_atomic(v_tx, v_jeton, '{"Wave": 14000}', 'Wave', v_tete, 'Essai kiosque', v_t);
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    PERFORM pg_temp.verifier(v_state = 'PC008', 'kiosque non autorisé : ' || v_state);
  END LOOP;
  PERFORM pg_temp.agir_comme(v_vendeur);
  v_state := 'aucune erreur';
  BEGIN
    PERFORM public.corriger_vente_rapide_atomic(v_tx, v_jeton, '{"Wave": 14000}', 'Wave', v_tete, 'Usurpation', v_gerant);
  EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
  PERFORM pg_temp.verifier(v_state = 'PC008', 'usurpation refusée : ' || v_state);
  PERFORM pg_temp.agir_comme(NULL);
  EXECUTE 'SET LOCAL ROLE service_role';
  PERFORM public.corriger_vente_rapide_atomic(v_tx, v_jeton, '{"Wave": 14000}', 'Wave', v_tete, 'Essai kiosque', v_vendeur);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.verifier((SELECT payment_method = 'wave' AND amount = 14000 FROM public.transactions WHERE id = v_tx), 'kiosque : vente corrigée');
  PERFORM pg_temp.verifier((SELECT count(*) = 1 FROM public.vente_rapide_corrections WHERE reason = 'Essai kiosque' AND corrected_by = v_vendeur AND corrected_by_name = 'Vendeur Test'), 'kiosque : auteur enregistré');
  v_tete := jsonb_build_array(jsonb_build_object('product_id', v_b, 'quantity', 1));

  -- 12. Session fermée
  UPDATE public.sales_sessions SET status = 'closed', closed_at = now() WHERE id = v_session;
  PERFORM pg_temp.agir_comme(v_gerant);
  PERFORM pg_temp.refuse('PC001', 'session fermée', v_tx, '{"Wave": 12000}', v_tete);
END $$;

SELECT 'TOUS LES TESTS OK' AS resultat;
ROLLBACK;
