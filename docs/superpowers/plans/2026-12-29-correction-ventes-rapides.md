# Correction des ventes rapides — Plan d'implémentation

> **Pour les agents :** SOUS-SKILL REQUIS : `superpowers:subagent-driven-development` (recommandé) ou `superpowers:executing-plans`, tâche par tâche. Les étapes utilisent des cases à cocher (`- [ ]`).

**Objectif :** permettre au vendeur et au gérant de corriger le paiement, les produits et les quantités d'une vente rapide pendant sa session de caisse, avec motif et historique.

**Architecture :** une RPC PostgreSQL atomique (`corriger_vente_rapide_atomic`) porte toutes les règles et écrit l'historique. Une action serveur l'appelle, une fenêtre dédiée prépare la saisie. La clôture de caisse recalcule ses totaux si une correction s'est glissée pendant son calcul.

**Stack :** Next.js (App Router, actions serveur), React, TypeScript, Zod, Supabase/PostgreSQL 17, Vitest (environnement `node`).

**Spec :** `docs/superpowers/specs/2026-12-29-correction-ventes-rapides-design.md`

## Contraintes globales

- Rôles autorisés à corriger : `vendeur`, `gerant`, `super_admin`, dans leur organisation.
- Une vente n'est corrigeable que si la session est ouverte et si `transactions.created_at >= sales_sessions.opened_at`.
- Motif : 3 à 500 caractères, espaces aux extrémités retirés.
- Le client n'envoie jamais de prix, de total ni d'identifiant d'organisation.
- Moyens de paiement : `Espèces`, `Orange Money`, `Wave`, `MTN MOMO`, `Moov Money`.
- Historique lisible par `gerant` et `super_admin` seulement ; écriture par la RPC seulement.
- Zones tactiles des nouveaux contrôles : 48 px. Textes en français. Respecter `DESIGN.md`.
- Ne jamais tester de SQL en production (`uwxljrdqrhubtoihmzcb`). Base de test : `ffbrgvwqhyavfilwktqv`.
- **La migration en production exige un accord explicite de l'utilisateur au moment de l'appliquer.**
- Ne pas ajouter `.impeccable/critique/` ni `supabase/.temp/cli-latest` aux commits.

## Préparation

Travailler sur une branche dédiée, créée depuis `design/atelier-gourmand`, car l'écran Commandes dépend de cette identité visuelle :

```bash
git switch -c feat/correction-ventes-rapides
```

## Fichiers

| Fichier | Rôle |
|---|---|
| `supabase/migrations/20261229200000_corriger_vente_rapide.sql` | Créé. Colonne, table, RLS, RPC |
| `supabase/tests/fixtures/vente_rapide_schema.sql` | Créé. Complète le schéma réduit de la base de test |
| `supabase/tests/corriger_vente_rapide.test.sql` | Créé. Tests SQL |
| `src/lib/domain/vente-rapide-correction.ts` (+ `.test.ts`) | Créé. Règles pures partagées par la fenêtre et l'historique |
| `src/lib/actions/vente-rapide-corrections.ts` (+ `.test.ts`) | Créé. Actions serveur |
| `src/types/supabase.ts` | Modifié. Types de la table, de la colonne et de la RPC |
| `src/lib/actions/session-utils.ts` (+ `.test.ts`) | Modifié. Recalcul à la clôture |
| `src/components/orders/EditVitrineSaleModal.tsx` | Créé. Fenêtre de correction |
| `src/components/orders/OrdersClient.tsx`, `src/app/(pâtisserie)/commandes/page.tsx` | Modifiés. Bouton et mention « Corrigée » |
| `src/components/orders/VenteRapideCorrectionsList.tsx`, `src/components/orders/AuditTabs.tsx` | Créés. Historique et onglets |
| `src/app/(pâtisserie)/commandes/audit/page.tsx` | Modifié. Chargement des corrections |

---

### Tâche 1 : migration et tests SQL

**Fichiers :**
- Créer : `supabase/tests/fixtures/vente_rapide_schema.sql`
- Créer : `supabase/tests/corriger_vente_rapide.test.sql`
- Créer : `supabase/migrations/20261229200000_corriger_vente_rapide.sql`

**Interfaces :**
- Produit : `public.corriger_vente_rapide_atomic(p_transaction_id uuid, p_expected_corrected_at timestamptz, p_payment_details jsonb, p_payment_method text, p_items jsonb, p_reason text) RETURNS timestamptz`
- Produit : `transactions.corrected_at timestamptz`, table `vente_rapide_corrections`
- Produit : les codes d'erreur métier `PC001` à `PC008`, dont le message est affichable tel quel

| Code | Sens |
|---|---|
| PC001 | caisse de la vente clôturée |
| PC002 | vente modifiée entre-temps |
| PC003 | stock insuffisant |
| PC004 | paiement invalide |
| PC005 | lignes ou motif invalides |
| PC006 | vente introuvable ou non corrigeable |
| PC007 | aucun changement |
| PC008 | droits insuffisants |

- [ ] **Étape 1 : réactiver la base de test**

Avec les outils MCP Supabase : `restore_project` sur `ffbrgvwqhyavfilwktqv`, puis `get_project` jusqu'à `ACTIVE_HEALTHY`. Vérifier ensuite qu'elle contient au moins deux organisations :

```sql
SELECT count(*) FROM public.organizations;
```

Attendu : 2 ou plus.

- [ ] **Étape 2 : écrire le complément de schéma de test**

La base de test ne contient qu'une partie du schéma. Ce script recrée seulement ce qui manque, avec les colonnes relevées en production le 2026-12-29. Ne jamais l'exécuter en production.

```sql
-- supabase/tests/fixtures/vente_rapide_schema.sql
-- BASE DE TEST UNIQUEMENT. Complète le schéma réduit, ne modifie pas l'existant.
CREATE TABLE IF NOT EXISTS public.customers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  phone TEXT,
  loyalty_points INTEGER,
  lifetime_points INTEGER,
  created_at TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.products (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  category TEXT NOT NULL,
  type TEXT NOT NULL,
  selling_price NUMERIC NOT NULL,
  track_stock BOOLEAN DEFAULT false,
  current_stock INTEGER DEFAULT 0,
  is_active BOOLEAN DEFAULT true,
  created_at TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.sales_sessions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
  opened_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  closed_at TIMESTAMPTZ,
  opened_by UUID,
  closed_by UUID,
  total_cash NUMERIC DEFAULT 0,
  total_mobile_money NUMERIC DEFAULT 0,
  total_orders INTEGER DEFAULT 0,
  metrics_snapshot JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS unique_open_session_per_org
  ON public.sales_sessions (organization_id) WHERE status = 'open';

CREATE TABLE IF NOT EXISTS public.transactions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  order_id UUID,
  client_name TEXT NOT NULL DEFAULT 'Vente vitrine',
  amount NUMERIC NOT NULL,
  payment_method TEXT NOT NULL,
  created_at TIMESTAMPTZ DEFAULT now(),
  created_by UUID,
  label_type TEXT NOT NULL
);
ALTER TABLE public.transactions
  ADD COLUMN IF NOT EXISTS payment_details JSONB,
  ADD COLUMN IF NOT EXISTS customer_id UUID,
  ADD COLUMN IF NOT EXISTS is_historical BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS order_payment_id UUID,
  ADD COLUMN IF NOT EXISTS deleted_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS reference_code TEXT
    GENERATED ALWAYS AS (UPPER(LEFT(id::text, 8))) STORED;

CREATE TABLE IF NOT EXISTS public.transaction_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  transaction_id UUID REFERENCES public.transactions(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  quantity INTEGER NOT NULL,
  unit_price NUMERIC NOT NULL,
  subtotal NUMERIC GENERATED ALWAYS AS (quantity * unit_price) STORED,
  product_id UUID REFERENCES public.products(id) ON DELETE SET NULL
);

CREATE OR REPLACE FUNCTION public.get_user_organization_id() RETURNS UUID
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT organization_id FROM public.profiles WHERE id = auth.uid() LIMIT 1;
$$;
CREATE OR REPLACE FUNCTION public.get_user_role() RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT role_slug FROM public.profiles WHERE id = auth.uid() LIMIT 1;
$$;
CREATE OR REPLACE FUNCTION public.is_super_admin() RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND role_slug = 'super_admin');
$$;
CREATE OR REPLACE FUNCTION public.normalize_payment_method(raw TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE lower(trim(COALESCE(raw, '')))
    WHEN 'espèces' THEN 'cash'
    WHEN 'especes' THEN 'cash'
    WHEN 'cash' THEN 'cash'
    WHEN 'orange money' THEN 'orange_money'
    WHEN 'orange_money' THEN 'orange_money'
    WHEN 'wave' THEN 'wave'
    WHEN 'mtn momo' THEN 'mobile_money'
    WHEN 'mobile money' THEN 'mobile_money'
    WHEN 'mobile_money' THEN 'mobile_money'
    WHEN 'moov money' THEN 'moov_money'
    WHEN 'moov_money' THEN 'moov_money'
    ELSE 'cash'
  END;
$$;
```

L'exécuter sur la base de test avec `execute_sql`. Si une table existait déjà avec une colonne manquante, l'erreur la nommera : ajouter un `ADD COLUMN IF NOT EXISTS` avec le type de production, puis relancer.

- [ ] **Étape 3 : écrire le test SQL**

```sql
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
    'public.corriger_vente_rapide_atomic(uuid,timestamptz,jsonb,text,jsonb,text)', 'EXECUTE'), 'anon ne peut pas exécuter');
  PERFORM pg_temp.verifier(has_function_privilege('authenticated',
    'public.corriger_vente_rapide_atomic(uuid,timestamptz,jsonb,text,jsonb,text)', 'EXECUTE'), 'authenticated peut exécuter');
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

  -- 12. Session fermée
  UPDATE public.sales_sessions SET status = 'closed', closed_at = now() WHERE id = v_session;
  PERFORM pg_temp.agir_comme(v_gerant);
  PERFORM pg_temp.refuse('PC001', 'session fermée', v_tx, '{"Wave": 12000}', v_tete);
END $$;

SELECT 'TOUS LES TESTS OK' AS resultat;
ROLLBACK;
```

- [ ] **Étape 4 : vérifier que le test échoue**

Exécuter le fichier sur la base de test. Attendu : erreur, car `corrected_at` ou la fonction n'existe pas.

- [ ] **Étape 5 : écrire la migration**

```sql
-- ============================================================
-- Migration : 20261229200000_corriger_vente_rapide
-- Objectif  : Corriger une vente rapide pendant sa session de caisse
--             (paiement, produits, quantités), avec motif et historique.
-- ============================================================

ALTER TABLE public.transactions ADD COLUMN IF NOT EXISTS corrected_at TIMESTAMPTZ;
COMMENT ON COLUMN public.transactions.corrected_at IS
  'Dernière correction de la vente rapide. Sert aussi de jeton contre les corrections simultanées.';

CREATE TABLE public.vente_rapide_corrections (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  transaction_id     UUID NOT NULL,
  reference_code     TEXT NOT NULL,
  session_id         UUID NOT NULL,
  corrected_by       UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  corrected_by_name  TEXT NOT NULL,
  reason             TEXT NOT NULL,
  before_snapshot    JSONB NOT NULL,
  after_snapshot     JSONB NOT NULL,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON COLUMN public.vente_rapide_corrections.transaction_id IS
  'Sans contrainte FK : l''historique survit à la suppression de la vente.';

CREATE INDEX idx_vente_rapide_corrections_org_created
  ON public.vente_rapide_corrections (organization_id, created_at DESC);
CREATE INDEX idx_vente_rapide_corrections_session
  ON public.vente_rapide_corrections (session_id);

ALTER TABLE public.vente_rapide_corrections ENABLE ROW LEVEL SECURITY;

CREATE POLICY "vente_rapide_corrections_select" ON public.vente_rapide_corrections
  FOR SELECT USING (
    public.is_super_admin()
    OR (public.get_user_role() = 'gerant' AND organization_id = public.get_user_organization_id())
  );

-- Aucune policy d'écriture : seule la RPC SECURITY DEFINER écrit ici.
REVOKE ALL ON public.vente_rapide_corrections FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.vente_rapide_corrections TO authenticated;
GRANT SELECT ON public.vente_rapide_corrections TO service_role;

-- État d'une vente, au même format avant et après correction.
CREATE FUNCTION public.vente_rapide_snapshot(p_transaction_id UUID)
RETURNS JSONB
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'amount', t.amount,
    'payment_method', t.payment_method,
    'payment_details', COALESCE(t.payment_details, '{}'::jsonb),
    'items', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'item_id', i.id, 'product_id', i.product_id, 'name', i.name,
        'quantity', i.quantity, 'unit_price', i.unit_price
      ) ORDER BY i.id)
      FROM public.transaction_items i
      WHERE i.transaction_id = t.id
    ), '[]'::jsonb)
  )
  FROM public.transactions t
  WHERE t.id = p_transaction_id;
$$;
REVOKE EXECUTE ON FUNCTION public.vente_rapide_snapshot(UUID) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.corriger_vente_rapide_atomic(
  p_transaction_id         UUID,
  p_expected_corrected_at  TIMESTAMPTZ,
  p_payment_details        JSONB,
  p_payment_method         TEXT,
  p_items                  JSONB,
  p_reason                 TEXT
)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c_methods CONSTANT TEXT[] := ARRAY['Espèces', 'Orange Money', 'Wave', 'MTN MOMO', 'Moov Money'];
  v_actor_id      UUID := auth.uid();
  v_org_id        UUID;
  v_role          TEXT;
  v_actor_name    TEXT;
  v_session_id    UUID;
  v_opened_at     TIMESTAMPTZ;
  v_tx            public.transactions%ROWTYPE;
  v_reason        TEXT := trim(COALESCE(p_reason, ''));
  v_before        JSONB;
  v_after         JSONB;
  v_total         NUMERIC;
  v_paid          NUMERIC;
  v_details       JSONB;
  v_method        TEXT;
  v_corrected_at  TIMESTAMPTZ := clock_timestamp();
  v_points        INTEGER;
  v_row           RECORD;
  v_product       RECORD;
BEGIN
  -- 1. Acteur
  SELECT organization_id, role_slug, full_name
  INTO v_org_id, v_role, v_actor_name
  FROM public.profiles
  WHERE id = v_actor_id AND is_active = true;

  IF v_org_id IS NULL OR v_role NOT IN ('vendeur', 'gerant', 'super_admin') THEN
    RAISE EXCEPTION 'Vous n''êtes pas autorisé à corriger cette vente.' USING ERRCODE = 'PC008';
  END IF;

  IF char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION 'Le motif doit contenir entre 3 et 500 caractères.' USING ERRCODE = 'PC005';
  END IF;

  -- 2. Session ouverte : FOR SHARE fait attendre une clôture simultanée
  SELECT id, opened_at INTO v_session_id, v_opened_at
  FROM public.sales_sessions
  WHERE organization_id = v_org_id AND status = 'open'
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'La caisse de cette vente est clôturée. Elle ne peut plus être corrigée.' USING ERRCODE = 'PC001';
  END IF;

  -- 3. Vente
  SELECT * INTO v_tx
  FROM public.transactions
  WHERE id = p_transaction_id
    AND organization_id = v_org_id
    AND label_type = 'VENTE_DIRECTE'
    AND order_id IS NULL
    AND order_payment_id IS NULL
    AND is_historical = false
    AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Vente introuvable ou non corrigeable.' USING ERRCODE = 'PC006';
  END IF;

  IF v_tx.created_at IS NULL OR v_tx.created_at < v_opened_at THEN
    RAISE EXCEPTION 'La caisse de cette vente est clôturée. Elle ne peut plus être corrigée.' USING ERRCODE = 'PC001';
  END IF;

  -- 4. Correction simultanée
  IF v_tx.corrected_at IS DISTINCT FROM p_expected_corrected_at THEN
    RAISE EXCEPTION 'Cette vente vient d''être modifiée. Rechargez la page.' USING ERRCODE = 'PC002';
  END IF;

  -- 5. Lignes
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'La vente doit contenir au moins un produit.' USING ERRCODE = 'PC005';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_items) AS x(item_id UUID, product_id UUID, quantity INTEGER)
    WHERE x.quantity IS NULL OR x.quantity NOT BETWEEN 1 AND 9999
       OR num_nonnulls(x.item_id, x.product_id) <> 1
  ) OR (
    SELECT count(x.item_id) <> count(DISTINCT x.item_id)
    FROM jsonb_to_recordset(p_items) AS x(item_id UUID)
  ) OR EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_items) AS x(item_id UUID)
    WHERE x.item_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.transaction_items i WHERE i.id = x.item_id AND i.transaction_id = v_tx.id
    )
  ) THEN
    RAISE EXCEPTION 'Les lignes de la vente sont invalides.' USING ERRCODE = 'PC005';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_items) AS x(product_id UUID)
    WHERE x.product_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.products p
      WHERE p.id = x.product_id AND p.organization_id = v_org_id AND p.is_active = true
    )
  ) THEN
    RAISE EXCEPTION 'Un produit ajouté n''est plus disponible.' USING ERRCODE = 'PC005';
  END IF;

  v_before := public.vente_rapide_snapshot(v_tx.id);

  -- 6. Une ligne conservée garde son prix ; un ajout prend le prix du catalogue
  DELETE FROM public.transaction_items i
  WHERE i.transaction_id = v_tx.id
    AND NOT EXISTS (
      SELECT 1 FROM jsonb_to_recordset(p_items) AS x(item_id UUID) WHERE x.item_id = i.id
    );

  UPDATE public.transaction_items i
  SET quantity = x.quantity
  FROM jsonb_to_recordset(p_items) AS x(item_id UUID, quantity INTEGER)
  WHERE i.id = x.item_id AND i.transaction_id = v_tx.id;

  INSERT INTO public.transaction_items (id, transaction_id, product_id, name, quantity, unit_price)
  SELECT gen_random_uuid(), v_tx.id, p.id, p.name, x.quantity, p.selling_price
  FROM jsonb_to_recordset(p_items) AS x(product_id UUID, quantity INTEGER)
  JOIN public.products p ON p.id = x.product_id AND p.organization_id = v_org_id;

  SELECT COALESCE(sum(quantity * unit_price), 0) INTO v_total
  FROM public.transaction_items WHERE transaction_id = v_tx.id;

  -- 7. Paiement
  IF p_payment_details IS NULL OR jsonb_typeof(p_payment_details) <> 'object' THEN
    RAISE EXCEPTION 'Le paiement est invalide.' USING ERRCODE = 'PC004';
  END IF;

  FOR v_row IN SELECT key, value FROM jsonb_each(p_payment_details) LOOP
    IF v_row.key <> ALL (c_methods) OR jsonb_typeof(v_row.value) <> 'number' THEN
      RAISE EXCEPTION 'Le paiement est invalide.' USING ERRCODE = 'PC004';
    END IF;
    IF v_row.value::text::numeric < 0 THEN
      RAISE EXCEPTION 'Un montant de paiement ne peut pas être négatif.' USING ERRCODE = 'PC004';
    END IF;
  END LOOP;

  SELECT COALESCE(sum(value::text::numeric), 0),
         COALESCE(jsonb_object_agg(key, value), '{}'::jsonb),
         CASE WHEN count(*) = 1 THEN min(key) WHEN count(*) > 1 THEN 'MIXTE' END
  INTO v_paid, v_details, v_method
  FROM jsonb_each(p_payment_details)
  WHERE value::text::numeric > 0;

  IF v_paid <> v_total THEN
    RAISE EXCEPTION 'La répartition des paiements doit être égale au total.' USING ERRCODE = 'PC004';
  END IF;

  IF v_method IS NULL THEN
    IF p_payment_method IS NULL OR p_payment_method <> ALL (c_methods) THEN
      RAISE EXCEPTION 'Le paiement est invalide.' USING ERRCODE = 'PC004';
    END IF;
    v_method := p_payment_method;
  END IF;

  -- 8. Stock : écart net, produits verrouillés par ordre d'id
  FOR v_row IN
    SELECT d.product_id, sum(d.qty)::INTEGER AS delta
    FROM (
      SELECT i.product_id, i.quantity AS qty
      FROM public.transaction_items i WHERE i.transaction_id = v_tx.id
      UNION ALL
      SELECT b.product_id, -b.quantity
      FROM jsonb_to_recordset(v_before->'items') AS b(product_id UUID, quantity INTEGER)
    ) d
    WHERE d.product_id IS NOT NULL
    GROUP BY d.product_id
    HAVING sum(d.qty) <> 0
    ORDER BY d.product_id
  LOOP
    SELECT name, track_stock, COALESCE(current_stock, 0) AS stock INTO v_product
    FROM public.products
    WHERE id = v_row.product_id AND organization_id = v_org_id
    FOR UPDATE;

    IF v_product.track_stock THEN
      IF v_row.delta > 0 AND v_product.stock < v_row.delta THEN
        RAISE EXCEPTION 'Stock insuffisant pour % (disponible : %).', v_product.name, v_product.stock
          USING ERRCODE = 'PC003';
      END IF;
      UPDATE public.products
      SET current_stock = v_product.stock - v_row.delta
      WHERE id = v_row.product_id AND organization_id = v_org_id;
    END IF;
  END LOOP;

  -- 9. Vente. Un paiement mixte est stocké 'cash', comme à l'encaissement :
  --    payment_details fait foi.
  UPDATE public.transactions
  SET amount = v_total,
      payment_method = public.normalize_payment_method(v_method),
      payment_details = v_details,
      corrected_at = v_corrected_at
  WHERE id = v_tx.id;

  v_after := public.vente_rapide_snapshot(v_tx.id);
  IF v_after = v_before THEN
    RAISE EXCEPTION 'Aucun changement à enregistrer.' USING ERRCODE = 'PC007';
  END IF;

  -- 10. Fidélité
  v_points := floor(v_total / 1000)::INTEGER - floor(v_tx.amount / 1000)::INTEGER;
  IF v_tx.customer_id IS NOT NULL AND v_points <> 0 THEN
    UPDATE public.customers
    SET loyalty_points = GREATEST(0, COALESCE(loyalty_points, 0) + v_points),
        lifetime_points = GREATEST(0, COALESCE(lifetime_points, 0) + v_points)
    WHERE id = v_tx.customer_id AND organization_id = v_org_id;
  END IF;

  -- 11. Historique
  INSERT INTO public.vente_rapide_corrections (
    organization_id, transaction_id, reference_code, session_id,
    corrected_by, corrected_by_name, reason, before_snapshot, after_snapshot
  ) VALUES (
    v_org_id, v_tx.id, upper(left(v_tx.id::text, 8)), v_session_id,
    v_actor_id, v_actor_name, v_reason, v_before, v_after
  );

  RETURN v_corrected_at;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.corriger_vente_rapide_atomic(UUID, TIMESTAMPTZ, JSONB, TEXT, JSONB, TEXT)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.corriger_vente_rapide_atomic(UUID, TIMESTAMPTZ, JSONB, TEXT, JSONB, TEXT)
  TO authenticated;
```

- [ ] **Étape 6 : appliquer sur la base de test et relancer le test**

`apply_migration` avec `project_id = ffbrgvwqhyavfilwktqv`, nom `corriger_vente_rapide`, puis exécuter le test. Attendu : `TOUS LES TESTS OK`.

- [ ] **Étape 7 : tester les accès simultanés**

Une transaction unique ne peut pas tester les verrous. Créer des données **validées** dans la base de test :

```sql
UPDATE public.sales_sessions SET status = 'closed'
WHERE status = 'open' AND organization_id = (SELECT id FROM public.organizations ORDER BY id LIMIT 1);
INSERT INTO auth.users (id, email) VALUES ('aaaaaaaa-0000-4000-8000-000000000001', 'verrou@test.local') ON CONFLICT DO NOTHING;
INSERT INTO public.profiles (id, organization_id, full_name, role_slug, is_active)
SELECT 'aaaaaaaa-0000-4000-8000-000000000001', id, 'Verrou', 'vendeur', true FROM public.organizations ORDER BY id LIMIT 1
ON CONFLICT (id) DO UPDATE SET role_slug = 'vendeur', is_active = true, organization_id = EXCLUDED.organization_id;
INSERT INTO public.sales_sessions (id, organization_id, status, opened_at)
SELECT 'aaaaaaaa-0000-4000-8000-000000000002', id, 'open', now() - interval '1 hour' FROM public.organizations ORDER BY id LIMIT 1;
INSERT INTO public.transactions (id, organization_id, client_name, amount, payment_method, payment_details, label_type, created_at)
SELECT 'aaaaaaaa-0000-4000-8000-000000000003', id, 'x', 1000, 'cash', '{"Espèces": 1000}', 'VENTE_DIRECTE', now() FROM public.organizations ORDER BY id LIMIT 1;
INSERT INTO public.transaction_items (id, transaction_id, name, quantity, unit_price)
VALUES ('aaaaaaaa-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000003', 'x', 1, 1000);
```

> **Constaté à l'exécution (2026-12-29) :** le connecteur exécute les appels « parallèles » en série. A et B ci-dessous ne se chevauchent donc pas et ne prouvent rien.
> Méthode retenue : lancer A par une tâche `pg_cron` temporaire, attendre dans la seconde connexion que `pg_stat_activity` montre A en `PgSleep`, puis tenter B ou C en mesurant l'attente. Utiliser une pâtisserie temporaire, pour ne fermer aucune session existante, puis tout retirer, extension comprise.
> Résultats : B attend 10,8 s puis `PC002` ; une clôture attend 10,1 s la fin de la correction ; une correction lancée pendant une clôture attend 9,9 s puis `PC001`, vente inchangée.

Envoyer A et B dans le même message, avec deux appels `execute_sql` parallèles :

```sql
-- A : correction gardée ouverte 8 s
BEGIN;
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-0000-4000-8000-000000000001"}', true),
       set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-4000-8000-000000000001', true);
SELECT public.corriger_vente_rapide_atomic('aaaaaaaa-0000-4000-8000-000000000003', NULL, '{"Wave": 1000}', 'Wave',
  '[{"item_id":"aaaaaaaa-0000-4000-8000-000000000004","quantity":1}]', 'Test verrou A');
SELECT pg_sleep(8);
COMMIT;
```

```sql
-- B : même vente, même jeton, 2 s plus tard
BEGIN;
SELECT pg_sleep(2);
SELECT set_config('request.jwt.claims', '{"sub":"aaaaaaaa-0000-4000-8000-000000000001"}', true),
       set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-4000-8000-000000000001', true);
SELECT public.corriger_vente_rapide_atomic('aaaaaaaa-0000-4000-8000-000000000003', NULL, '{"Orange Money": 1000}', 'Orange Money',
  '[{"item_id":"aaaaaaaa-0000-4000-8000-000000000004","quantity":1}]', 'Test verrou B');
COMMIT;
```

Attendu : A réussit, B échoue avec « Cette vente vient d'être modifiée ».

Remettre la vente à zéro, puis relancer A en parallèle de C :

```sql
UPDATE public.transactions SET corrected_at = NULL, payment_method = 'cash', payment_details = '{"Espèces": 1000}'
WHERE id = 'aaaaaaaa-0000-4000-8000-000000000003';
```

```sql
-- C : clôture 2 s plus tard ; doit attendre la fin de A
SELECT pg_sleep(2);
WITH debut AS MATERIALIZED (SELECT clock_timestamp() AS t),
maj AS (
  UPDATE public.sales_sessions SET status = 'closed', closed_at = now()
  WHERE id = 'aaaaaaaa-0000-4000-8000-000000000002' AND status = 'open' AND (SELECT t FROM debut) IS NOT NULL
  RETURNING clock_timestamp() AS fin
)
SELECT maj.fin - debut.t AS attente FROM maj, debut;
```

Attendu : `attente` de plusieurs secondes. Si les appels ne se chevauchent pas, relancer avec un `pg_sleep` plus long dans A.

Nettoyer uniquement ces lignes :

```sql
DELETE FROM public.vente_rapide_corrections WHERE transaction_id = 'aaaaaaaa-0000-4000-8000-000000000003';
DELETE FROM public.transactions WHERE id = 'aaaaaaaa-0000-4000-8000-000000000003';
DELETE FROM public.sales_sessions WHERE id = 'aaaaaaaa-0000-4000-8000-000000000002';
DELETE FROM public.profiles WHERE id = 'aaaaaaaa-0000-4000-8000-000000000001';
DELETE FROM auth.users WHERE id = 'aaaaaaaa-0000-4000-8000-000000000001';
```

- [ ] **Étape 8 : commit**

```bash
git add supabase/migrations/20261229200000_corriger_vente_rapide.sql supabase/tests/corriger_vente_rapide.test.sql supabase/tests/fixtures/vente_rapide_schema.sql docs/superpowers/specs/2026-12-29-correction-ventes-rapides-design.md docs/superpowers/plans/2026-12-29-correction-ventes-rapides.md
git commit -m "feat(caisse): RPC de correction des ventes rapides"
```

---

### Tâche 2 : règles partagées

**Fichiers :**
- Créer : `src/lib/domain/vente-rapide-correction.ts`
- Test : `src/lib/domain/vente-rapide-correction.test.ts`

**Interfaces :**
- Consomme : `PAYMENT_METHODS`, `emptyPaymentBreakdown`, `normalizePaymentDetails`, `paymentBreakdownTotal` de `./payments`
- Produit : `VenteRapideSnapshot`, `CorrectionChange`, `canCorrectVenteRapide`, `readSalePayment`, `primaryPaymentMethod`, `isMixedPayment`, `isValidCorrectionReason`, `describeCorrection`

- [ ] **Étape 1 : écrire le test**

```ts
import { describe, expect, it } from 'vitest'
import {
  canCorrectVenteRapide,
  describeCorrection,
  isMixedPayment,
  isValidCorrectionReason,
  primaryPaymentMethod,
  readSalePayment,
  type VenteRapideSnapshot,
} from './vente-rapide-correction'

const sale = {
  created_at: '2026-12-29T18:25:59.228281+00:00',
  order_id: null,
  label_type: 'VENTE_DIRECTE',
  is_historical: false,
}
const context = { roleSlug: 'vendeur', sessionOpenedAt: '2026-12-29T15:49:12+00:00', isConsultationMode: false }

const snapshot = (patch: Partial<VenteRapideSnapshot> = {}): VenteRapideSnapshot => ({
  amount: 10000,
  payment_method: 'cash',
  payment_details: { Espèces: 10000 },
  items: [{ item_id: 'i1', product_id: 'p1', name: 'Cake A', quantity: 1, unit_price: 10000 }],
  ...patch,
})
// toLocaleString('fr-FR') utilise des espaces insécables.
const plain = (value: unknown) => JSON.parse(JSON.stringify(value).replace(/[\u00a0\u202f]/g, ' '))

describe('canCorrectVenteRapide', () => {
  it('accepte vendeur, gérant et super_admin pendant la session', () => {
    for (const roleSlug of ['vendeur', 'gerant', 'super_admin']) {
      expect(canCorrectVenteRapide(sale, { ...context, roleSlug })).toBe(true)
    }
  })

  it('refuse hors session, en consultation ou pour un autre rôle', () => {
    expect(canCorrectVenteRapide(sale, { ...context, sessionOpenedAt: null })).toBe(false)
    expect(canCorrectVenteRapide(sale, { ...context, sessionOpenedAt: '2026-12-29T19:00:00+00:00' })).toBe(false)
    expect(canCorrectVenteRapide(sale, { ...context, isConsultationMode: true })).toBe(false)
    expect(canCorrectVenteRapide(sale, { ...context, roleSlug: 'patissier' })).toBe(false)
  })

  it('refuse une vente historique, liée ou sans date', () => {
    expect(canCorrectVenteRapide({ ...sale, is_historical: true }, context)).toBe(false)
    expect(canCorrectVenteRapide({ ...sale, order_id: 'o1' }, context)).toBe(false)
    expect(canCorrectVenteRapide({ ...sale, created_at: null }, context)).toBe(false)
  })
})

describe('paiement', () => {
  it('fait confiance à la répartition plutôt qu’à payment_method', () => {
    const mixed = { amount: 10000, payment_method: 'cash', payment_details: { Wave: 4000, Espèces: 6000 } }
    expect(readSalePayment(mixed)).toMatchObject({ Wave: 4000, Espèces: 6000 })
    expect(isMixedPayment(mixed)).toBe(true)
  })

  it('retombe sur payment_method sans répartition, avec les codes de la base', () => {
    const mtn = { amount: 5000, payment_method: 'mobile_money', payment_details: null }
    expect(readSalePayment(mtn)['MTN MOMO']).toBe(5000)
    expect(primaryPaymentMethod(mtn)).toBe('MTN MOMO')
    expect(isMixedPayment(mtn)).toBe(false)
  })

  it('accepte aussi un libellé comme payment_method', () => {
    expect(primaryPaymentMethod({ amount: 0, payment_method: 'Wave', payment_details: {} })).toBe('Wave')
  })
})

describe('isValidCorrectionReason', () => {
  it('exige 3 à 500 caractères utiles', () => {
    expect(isValidCorrectionReason('  ab ')).toBe(false)
    expect(isValidCorrectionReason('abc')).toBe(true)
    expect(isValidCorrectionReason('a'.repeat(501))).toBe(false)
  })
})

describe('describeCorrection', () => {
  it('ne renvoie rien sans changement', () => {
    expect(describeCorrection(snapshot(), snapshot(), 'FCFA')).toEqual([])
  })

  it('décrit un changement de moyen de paiement', () => {
    const after = snapshot({ payment_method: 'wave', payment_details: { Wave: 10000 } })
    expect(describeCorrection(snapshot(), after, 'FCFA')).toEqual([{ label: 'Paiement', before: 'Espèces', after: 'Wave' }])
  })

  it('décrit produits, total et paiement mixte', () => {
    const after = snapshot({
      amount: 12000,
      payment_details: { Wave: 2000, Espèces: 10000 },
      items: [{ item_id: null, product_id: 'p2', name: 'Cake B', quantity: 1, unit_price: 12000 }],
    })
    expect(plain(describeCorrection(snapshot(), after, 'FCFA'))).toEqual([
      { label: 'Produits', before: '1 × Cake A', after: '1 × Cake B' },
      { label: 'Total', before: '10 000 FCFA', after: '12 000 FCFA' },
      { label: 'Paiement', before: 'Espèces', after: 'Espèces 10 000 FCFA + Wave 2 000 FCFA' },
    ])
  })
})
```

- [ ] **Étape 2 : vérifier l'échec**

Lancer : `npx vitest run src/lib/domain/vente-rapide-correction.test.ts`
Attendu : ÉCHEC, module introuvable.

- [ ] **Étape 3 : écrire le module**

```ts
import {
  emptyPaymentBreakdown,
  normalizePaymentDetails,
  PAYMENT_METHODS,
  paymentBreakdownTotal,
  type CanonicalPaymentMethod,
  type PaymentBreakdown,
  type PaymentDetails,
} from './payments'

export const CORRECTION_REASON_MIN = 3
export const CORRECTION_REASON_MAX = 500

const CORRECTION_ROLES = ['vendeur', 'gerant', 'super_admin']

/** Codes écrits par normalize_payment_method() en base. */
const DB_METHODS: Record<string, CanonicalPaymentMethod> = {
  cash: 'Espèces',
  orange_money: 'Orange Money',
  wave: 'Wave',
  mobile_money: 'MTN MOMO',
  moov_money: 'Moov Money',
}

export type VenteRapideSnapshotItem = {
  item_id: string | null
  product_id: string | null
  name: string
  quantity: number
  unit_price: number
}

export type VenteRapideSnapshot = {
  amount: number
  payment_method: string
  payment_details: PaymentDetails
  items: VenteRapideSnapshotItem[]
}

export type CorrectionChange = { label: string; before: string; after: string }

type SalePayment = { amount: number | null; payment_method: string | null; payment_details: unknown }

/** Aide d'affichage seulement : la base reste seule juge. */
export function canCorrectVenteRapide(
  sale: { created_at: string | null; order_id: string | null; label_type: string | null; is_historical?: boolean | null },
  context: { roleSlug: string; sessionOpenedAt: string | null; isConsultationMode: boolean }
): boolean {
  if (context.isConsultationMode || !context.sessionOpenedAt || !sale.created_at) return false
  if (!CORRECTION_ROLES.includes(context.roleSlug)) return false
  if (sale.order_id || sale.is_historical || sale.label_type !== 'VENTE_DIRECTE') return false
  return Date.parse(sale.created_at) >= Date.parse(context.sessionOpenedAt)
}

/** Moyen principal : celui de la répartition, sinon celui de payment_method. */
export function primaryPaymentMethod(sale: SalePayment): CanonicalPaymentMethod {
  const breakdown = normalizePaymentDetails(sale.payment_details as PaymentDetails | null)
  return PAYMENT_METHODS.find(method => breakdown[method] > 0)
    ?? PAYMENT_METHODS.find(method => method === sale.payment_method)
    ?? DB_METHODS[sale.payment_method ?? '']
    ?? 'Espèces'
}

export function readSalePayment(sale: SalePayment): PaymentBreakdown {
  const breakdown = normalizePaymentDetails(sale.payment_details as PaymentDetails | null)
  if (paymentBreakdownTotal(breakdown) > 0) return breakdown
  return { ...emptyPaymentBreakdown(), [primaryPaymentMethod(sale)]: Number(sale.amount) || 0 }
}

export function isMixedPayment(sale: SalePayment): boolean {
  const breakdown = readSalePayment(sale)
  return PAYMENT_METHODS.filter(method => breakdown[method] > 0).length > 1
}

export function isValidCorrectionReason(reason: string): boolean {
  const length = reason.trim().length
  return length >= CORRECTION_REASON_MIN && length <= CORRECTION_REASON_MAX
}

function money(amount: number, currency: string): string {
  return `${amount.toLocaleString('fr-FR')} ${currency}`.trim()
}

function describePayment(snapshot: VenteRapideSnapshot, currency: string): string {
  const breakdown = readSalePayment(snapshot)
  const used = PAYMENT_METHODS.filter(method => breakdown[method] > 0)
  if (used.length <= 1) return primaryPaymentMethod(snapshot)
  return used.map(method => `${method} ${money(breakdown[method], currency)}`).join(' + ')
}

function describeItems(snapshot: VenteRapideSnapshot): string {
  return snapshot.items.map(item => `${item.quantity} × ${item.name}`).sort().join(', ')
}

/** Différences lisibles, utilisées par la fenêtre de correction et par l'historique. */
export function describeCorrection(
  before: VenteRapideSnapshot,
  after: VenteRapideSnapshot,
  currency: string
): CorrectionChange[] {
  return [
    { label: 'Produits', before: describeItems(before), after: describeItems(after) },
    { label: 'Total', before: money(Number(before.amount), currency), after: money(Number(after.amount), currency) },
    { label: 'Paiement', before: describePayment(before, currency), after: describePayment(after, currency) },
  ].filter(change => change.before !== change.after)
}
```

- [ ] **Étape 4 : vérifier le succès**

Lancer : `npx vitest run src/lib/domain/vente-rapide-correction.test.ts`
Attendu : tous les tests passent.

- [ ] **Étape 5 : commit**

```bash
git add src/lib/domain/vente-rapide-correction.ts src/lib/domain/vente-rapide-correction.test.ts
git commit -m "feat(caisse): règles de correction des ventes rapides"
```

---

### Tâche 3 : actions serveur

**Fichiers :**
- Modifier : `src/types/supabase.ts`
- Créer : `src/lib/actions/vente-rapide-corrections.ts`
- Test : `src/lib/actions/vente-rapide-corrections.test.ts`

**Interfaces :**
- Consomme : la RPC et les codes `PC…` de la tâche 1, `VenteRapideSnapshot` de la tâche 2
- Produit : `corrigerVenteRapide(input: unknown): Promise<{ success: true } | { error: string }>`
- Produit : `getVenteRapideCorrections(filters?: { page?: number; pageSize?: number }): Promise<{ entries: VenteRapideCorrectionEntry[]; count: number; hasMore: boolean } | { error: string }>`
- Produit : le type `VenteRapideCorrectionEntry`

- [ ] **Étape 1 : compléter les types Supabase**

Dans `src/types/supabase.ts`, ajouter à `transactions` : `corrected_at: string | null` dans `Row`, `corrected_at?: string | null` dans `Insert` et `Update`.

Ajouter dans `Tables` :

```ts
      vente_rapide_corrections: {
        Row: {
          after_snapshot: Json
          before_snapshot: Json
          corrected_by: string | null
          corrected_by_name: string
          created_at: string
          id: string
          organization_id: string
          reason: string
          reference_code: string
          session_id: string
          transaction_id: string
        }
        Insert: {
          after_snapshot: Json
          before_snapshot: Json
          corrected_by?: string | null
          corrected_by_name: string
          created_at?: string
          id?: string
          organization_id: string
          reason: string
          reference_code: string
          session_id: string
          transaction_id: string
        }
        Update: {
          after_snapshot?: Json
          before_snapshot?: Json
          corrected_by?: string | null
          corrected_by_name?: string
          created_at?: string
          id?: string
          organization_id?: string
          reason?: string
          reference_code?: string
          session_id?: string
          transaction_id?: string
        }
        Relationships: [
          {
            foreignKeyName: "vente_rapide_corrections_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "vente_rapide_corrections_corrected_by_fkey"
            columns: ["corrected_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
```

Ajouter dans `Functions` :

```ts
      corriger_vente_rapide_atomic: {
        Args: {
          p_expected_corrected_at: string | null
          p_items: Json
          p_payment_details: Json
          p_payment_method: string
          p_reason: string
          p_transaction_id: string
        }
        Returns: string
      }
```

- [ ] **Étape 2 : écrire le test**

```ts
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { callsTo, createSupabaseFake, hasOp } from '@/test/supabase-fake'

const { rpc, requireRoleContext, requireOpenSalesSession } = vi.hoisted(() => ({
  rpc: vi.fn(),
  requireRoleContext: vi.fn(),
  requireOpenSalesSession: vi.fn(),
}))

vi.mock('next/cache', () => ({ revalidatePath: vi.fn() }))
vi.mock('@/lib/utils/subscription', () => ({ ensureActiveSubscription: vi.fn().mockResolvedValue({ active: true }) }))
vi.mock('@/lib/auth/organization-context', () => ({
  AuthContextError: class AuthContextError extends Error {},
  requireRoleContext,
  requireOpenSalesSession,
}))

import { corrigerVenteRapide, getVenteRapideCorrections } from './vente-rapide-corrections'

const SALE_ID = '33333333-3333-4333-8333-333333333333'
const ITEM_ID = '44444444-4444-4444-8444-444444444444'
const PRODUCT_ID = '55555555-5555-4555-8555-555555555555'
const TOKEN = '2026-12-29T18:40:00.123456+00:00'

const input = (patch: Record<string, unknown> = {}) => ({
  transactionId: SALE_ID,
  expectedCorrectedAt: TOKEN,
  paymentMethod: 'Wave',
  paymentDetails: { Wave: 12000 },
  items: [{ item_id: ITEM_ID, quantity: 1 }, { product_id: PRODUCT_ID, quantity: 2 }],
  reason: '  Payé par Wave  ',
  ...patch,
})

describe('corrigerVenteRapide', () => {
  beforeEach(() => {
    rpc.mockReset().mockResolvedValue({ data: TOKEN, error: null })
    requireOpenSalesSession.mockReset().mockResolvedValue('session-1')
    requireRoleContext.mockReset().mockResolvedValue({ supabase: { rpc }, organizationId: 'org-1', role: 'vendeur' })
  })

  it('transmet la saisie, sans prix ni organisation, et garde le jeton intact', async () => {
    expect(await corrigerVenteRapide(input())).toEqual({ success: true })
    expect(rpc).toHaveBeenCalledWith('corriger_vente_rapide_atomic', {
      p_transaction_id: SALE_ID,
      p_expected_corrected_at: TOKEN,
      p_payment_details: { Wave: 12000 },
      p_payment_method: 'Wave',
      p_items: [{ item_id: ITEM_ID, quantity: 1 }, { product_id: PRODUCT_ID, quantity: 2 }],
      p_reason: 'Payé par Wave',
    })
    expect(requireRoleContext).toHaveBeenCalledWith(['vendeur', 'gerant', 'super_admin'])
  })

  it.each([
    ['un prix envoyé', { items: [{ product_id: PRODUCT_ID, quantity: 1, unit_price: 1 }] }],
    ['une quantité décimale', { items: [{ item_id: ITEM_ID, quantity: 1.5 }] }],
    ['aucune ligne', { items: [] }],
    ['un moyen inconnu', { paymentDetails: { Chèque: 12000 } }],
    ['un montant négatif', { paymentDetails: { Wave: -1 } }],
    ['un motif trop court', { reason: ' x ' }],
  ])('refuse %s sans appeler la base', async (_label, patch) => {
    expect(await corrigerVenteRapide(input(patch))).toHaveProperty('error')
    expect(rpc).not.toHaveBeenCalled()
  })

  it('affiche les messages métier', async () => {
    rpc.mockResolvedValue({ data: null, error: { code: 'PC003', message: 'Stock insuffisant pour Cake B (disponible : 2).' } })
    expect(await corrigerVenteRapide(input())).toEqual({ error: 'Stock insuffisant pour Cake B (disponible : 2).' })
  })

  it('masque les erreurs techniques', async () => {
    vi.spyOn(console, 'error').mockImplementationOnce(() => {})
    rpc.mockResolvedValue({ data: null, error: { code: '40P01', message: 'deadlock detected' } })
    expect(await corrigerVenteRapide(input())).toEqual({ error: "La correction n'a pas été enregistrée. Réessayez." })
  })
})

describe('getVenteRapideCorrections', () => {
  it("lit une page de l'organisation, pour le gérant", async () => {
    const fake = createSupabaseFake({
      vente_rapide_corrections: () => ({ data: [{ id: 'c1' }], error: null, count: 31 }),
    })
    requireRoleContext.mockReset().mockResolvedValue({ supabase: fake.client, organizationId: 'org-1', role: 'gerant' })

    expect(await getVenteRapideCorrections({ page: 1, pageSize: 30 })).toEqual({ entries: [{ id: 'c1' }], count: 31, hasMore: true })
    expect(requireRoleContext).toHaveBeenCalledWith(['gerant', 'super_admin'])
    const [call] = callsTo(fake.calls, 'vente_rapide_corrections')
    expect(hasOp(call, 'eq', ['organization_id', 'org-1'])).toBe(true)
    expect(hasOp(call, 'range', [0, 29])).toBe(true)
  })
})
```

- [ ] **Étape 3 : vérifier l'échec**

Lancer : `npx vitest run src/lib/actions/vente-rapide-corrections.test.ts`
Attendu : ÉCHEC, module introuvable.

- [ ] **Étape 4 : écrire les actions**

```ts
'use server'

import { revalidatePath } from 'next/cache'
import { z } from 'zod'
import { AuthContextError, requireOpenSalesSession, requireRoleContext } from '@/lib/auth/organization-context'
import {
  CORRECTION_REASON_MAX,
  CORRECTION_REASON_MIN,
  type VenteRapideSnapshot,
} from '@/lib/domain/vente-rapide-correction'
import { ensureActiveSubscription } from '@/lib/utils/subscription'

const GENERIC_ERROR = "La correction n'a pas été enregistrée. Réessayez."

const quantity = z.number().int().min(1).max(9999)
const amount = z.number().min(0).optional()

const correctionSchema = z.object({
  transactionId: z.string().uuid(),
  // Transmis tel quel : passer par Date perdrait les microsecondes du jeton.
  expectedCorrectedAt: z.string().min(1).nullable(),
  paymentMethod: z.enum(['Espèces', 'Orange Money', 'Wave', 'MTN MOMO', 'Moov Money']),
  paymentDetails: z.object({
    'Espèces': amount,
    'Orange Money': amount,
    Wave: amount,
    'MTN MOMO': amount,
    'Moov Money': amount,
  }).strict(),
  items: z.array(z.union([
    z.object({ item_id: z.string().uuid(), quantity }).strict(),
    z.object({ product_id: z.string().uuid(), quantity }).strict(),
  ])).min(1).max(100),
  reason: z.string().trim().min(CORRECTION_REASON_MIN).max(CORRECTION_REASON_MAX),
}).strict()

export type VenteRapideCorrectionEntry = {
  id: string
  transaction_id: string
  reference_code: string
  corrected_by_name: string
  reason: string
  before_snapshot: VenteRapideSnapshot
  after_snapshot: VenteRapideSnapshot
  created_at: string
}

export async function corrigerVenteRapide(input: unknown): Promise<{ success: true } | { error: string }> {
  const parsed = correctionSchema.safeParse(input)
  if (!parsed.success) return { error: 'Vérifiez les produits, le paiement et le motif.' }

  try {
    await ensureActiveSubscription()
    const context = await requireRoleContext(['vendeur', 'gerant', 'super_admin'])
    await requireOpenSalesSession(context)

    const { error } = await context.supabase.rpc('corriger_vente_rapide_atomic', {
      p_transaction_id: parsed.data.transactionId,
      p_expected_corrected_at: parsed.data.expectedCorrectedAt,
      p_payment_details: parsed.data.paymentDetails,
      p_payment_method: parsed.data.paymentMethod,
      p_items: parsed.data.items,
      p_reason: parsed.data.reason,
    })

    if (error) {
      // PC… : erreurs métier de la RPC, rédigées pour l'utilisateur.
      if (error.code?.startsWith('PC')) return { error: error.message }
      console.error('[vente-rapide] correction refusée par la base', { code: error.code })
      return { error: GENERIC_ERROR }
    }

    for (const path of ['/commandes', '/caisse', '/dashboard', '/catalogue']) revalidatePath(path)
    return { success: true }
  } catch (e: unknown) {
    if (e instanceof AuthContextError) return { error: e.message }
    console.error('[vente-rapide] correction impossible')
    return { error: GENERIC_ERROR }
  }
}

export async function getVenteRapideCorrections(
  filters: { page?: number; pageSize?: number } = {}
): Promise<{ entries: VenteRapideCorrectionEntry[]; count: number; hasMore: boolean } | { error: string }> {
  try {
    const { supabase, organizationId } = await requireRoleContext(['gerant', 'super_admin'])
    const page = Math.max(1, Math.trunc(filters.page ?? 1))
    const pageSize = Math.min(100, Math.max(1, Math.trunc(filters.pageSize ?? 30)))
    const from = (page - 1) * pageSize
    const to = from + pageSize - 1

    const { data, error, count } = await supabase
      .from('vente_rapide_corrections')
      .select('id, transaction_id, reference_code, corrected_by_name, reason, before_snapshot, after_snapshot, created_at', { count: 'exact' })
      .eq('organization_id', organizationId)
      .order('created_at', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to)

    if (error) return { error: "L'historique des corrections est indisponible." }
    return {
      entries: (data ?? []) as unknown as VenteRapideCorrectionEntry[],
      count: count ?? 0,
      hasMore: (count ?? 0) > to + 1,
    }
  } catch (e: unknown) {
    if (e instanceof AuthContextError) return { error: e.message }
    return { error: "L'historique des corrections est indisponible." }
  }
}
```

- [ ] **Étape 5 : vérifier le succès**

Lancer en parallèle : `npx vitest run src/lib/actions/vente-rapide-corrections.test.ts` et `npm run typecheck`
Attendu : tests verts, aucune nouvelle erreur de type.

- [ ] **Étape 6 : commit**

```bash
git add src/types/supabase.ts src/lib/actions/vente-rapide-corrections.ts src/lib/actions/vente-rapide-corrections.test.ts
git commit -m "feat(caisse): actions de correction des ventes rapides"
```

---

### Tâche 4 : totaux exacts à la clôture

**Fichiers :**
- Modifier : `src/lib/actions/session-utils.ts` (`closeSingleSession`)
- Test : `src/lib/actions/session-utils.test.ts`

**Interfaces :**
- Consomme : `vente_rapide_corrections.session_id`
- Produit : signature de `closeSingleSession` inchangée

Principe : compter les corrections de la session avant de lire les ventes, puis après la fermeture. Un nombre différent ou un comptage en échec déclenche un recalcul. Comparer des nombres évite de dépendre de l'horloge du serveur Next.js.

- [ ] **Étape 1 : ajouter les tests**

À la fin de `session-utils.test.ts`, et ajouter `type FakeResult` à l'import de `@/test/supabase-fake` :

```ts
describe('closeSingleSession : correction pendant la clôture', () => {
  const sale = (method: string) => ({ amount: 1000, payment_method: 'cash', payment_details: { [method]: 1000 }, label_type: 'VENTE_DIRECTE' })
  const isTotalsRead = (ops: Array<[string, unknown[]]>) =>
    ops.some(([op, args]) => op === 'select' && args[0] === 'amount, payment_method, payment_details, label_type')

  function setup(counts: Array<number | null>, secondRead: FakeResult) {
    let countCall = 0
    let totalsRead = 0
    const fake = createSupabaseFake({
      profiles: call => (isSingle(call)
        ? { data: { id: 'manager-1', full_name: 'Koffi', role_slug: 'gerant' }, error: null }
        : { data: [], error: null }),
      vente_rapide_corrections: () => {
        const count = counts[countCall++]
        return count === null ? { data: null, error: { message: 'indisponible' } } : { data: null, error: null, count }
      },
      transactions: call => {
        if (!isTotalsRead(call.ops)) return { data: [], error: null }
        totalsRead += 1
        return totalsRead === 1 ? { data: [sale('Espèces')], error: null } : secondRead
      },
    })
    state.client = fake.client
    state.send = vi.fn(async () => ({ data: { id: 'email-1' }, error: null }))
    return { fake, reads: () => totalsRead }
  }

  const updates = (fake: ReturnType<typeof createSupabaseFake>) =>
    callsTo(fake.calls, 'sales_sessions')
      .flatMap(call => call.ops.filter(([op]) => op === 'update').map(([, args]) => args[0] as Record<string, unknown>))

  it('ne recalcule rien sans nouvelle correction', async () => {
    const { fake, reads } = setup([2, 2], { data: [], error: null })
    await closeSingleSession('session-1', null, SESSION)
    expect(reads()).toBe(1)
    expect(updates(fake)).toHaveLength(1)
  })

  it('fige les totaux corrigés', async () => {
    const { fake } = setup([0, 1], { data: [sale('Wave')], error: null })
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result).toMatchObject({ success: true, emailSent: true })
    const last = updates(fake).at(-1)
    expect(last).toMatchObject({ total_cash: 0, total_mobile_money: 1000 })
    expect(last?.metrics_snapshot).toMatchObject({ totalEspeces: 0, totalWave: 1000 })
  })

  it('recalcule par prudence si le comptage échoue', async () => {
    const { reads } = setup([null, 0], { data: [sale('Espèces')], error: null })
    await closeSingleSession('session-1', null, SESSION)
    expect(reads()).toBe(2)
  })

  it("n'envoie pas de rapport faux si le recalcul échoue", async () => {
    vi.spyOn(console, 'error').mockImplementationOnce(() => {})
    setup([0, 1], { data: null, error: { message: 'réseau' } })
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result).toMatchObject({ success: true, emailSent: false })
    expect(state.send).not.toHaveBeenCalled()
  })
})
```

- [ ] **Étape 2 : vérifier l'échec**

Lancer : `npx vitest run src/lib/actions/session-utils.test.ts`
Attendu : « fige les totaux corrigés », « recalcule par prudence » et « n'envoie pas de rapport faux » échouent.

- [ ] **Étape 3 : implémenter**

Avant `closeSingleSession`, ajouter :

```ts
/** Nombre de corrections de ventes rapides de la session ; null si illisible. */
async function countSessionCorrections(
    supabaseAdmin: ReturnType<typeof createAdminClient>,
    orgId: string,
    sessionId: string
): Promise<number | null> {
    const { count, error } = await supabaseAdmin
        .from('vente_rapide_corrections')
        .select('id', { count: 'exact', head: true })
        .eq('organization_id', orgId)
        .eq('session_id', sessionId)
    return error ? null : count ?? 0
}
```

Remplacer la lecture de `periodTransactions` par :

```ts
    // Compté AVANT la lecture des ventes : une correction validée ensuite sera détectée.
    const correctionsBefore = await countSessionCorrections(supabaseAdmin, orgId, sessionId)

    // Récupération des transactions depuis l'ouverture de la session.
    // Les imports historiques (commandes papier) ne sont pas passés par cette caisse.
    const readTransactions = () => supabaseAdmin
        .from('transactions')
        .select('amount, payment_method, payment_details, label_type')
        .eq('organization_id', orgId)
        .is('deleted_at', null)
        .eq('is_historical', false)
        .gte('created_at', sessionStart)
        .lte('created_at', closingWindowEnd)
    const { data: periodTransactions } = await readTransactions()
```

Remplacer `const metrics = …`, la déstructuration qui suit et les constantes `totalEspeces` à `totalMoovMoney` par la ligne suivante, en gardant `const currency = …` :

```ts
    let metrics = calculateCaisseMetrics(transactions, orders)
```

Juste avant « 4. CLÔTURE OFFICIELLE EN DB », ajouter :

```ts
    const sessionTotals = (m: typeof metrics) => ({
        total_cash: m.totalCash,
        total_mobile_money: m.totalMobileMoney,
        total_orders: m.totalOrders,
        metrics_snapshot: {
            totalRevenue: m.totalRevenue,
            totalCash: m.totalCash,
            totalMobileMoney: m.totalMobileMoney,
            totalEspeces: m.paymentBreakdown['Espèces'],
            totalOrangeMoney: m.paymentBreakdown['Orange Money'],
            totalWave: m.paymentBreakdown.Wave,
            totalMtnMomo: m.paymentBreakdown['MTN MOMO'],
            totalMoovMoney: m.paymentBreakdown['Moov Money'],
            totalAcomptes: m.totalAcomptes,
            totalSoldes: m.totalSoldes,
            totalVentesDirectes: m.totalVentesDirectes,
            totalPending: m.totalPending,
            totalOrders: m.totalOrders,
            completedOrders: m.completedOrders,
            alertItems,
            expenses: expensesSummary,
            generatedAt: new Date().toISOString(),
        },
    })
```

Dans la mise à jour existante, remplacer `total_cash`, `total_mobile_money`, `total_orders` et `metrics_snapshot` par `...sessionTotals(metrics)`. Garder `status`, `closed_at`, `closed_by` et les filtres.

Après le bloc `if (updateError) { … }`, ajouter :

```ts
    // 4b. CORRECTION PENDANT LA CLÔTURE
    // La fermeture a attendu toute correction en cours (verrou de la RPC) et les
    // suivantes sont refusées : ce second comptage est donc définitif.
    const correctionsAfter = await countSessionCorrections(supabaseAdmin, orgId, sessionId)
    if (correctionsBefore === null || correctionsAfter === null || correctionsBefore !== correctionsAfter) {
        const { data: freshTransactions, error: freshError } = await readTransactions()
        let recalculationFailed = Boolean(freshError)
        if (!freshError) {
            metrics = calculateCaisseMetrics(freshTransactions ?? [], orders)
            const { error: totalsError } = await supabaseAdmin
                .from('sales_sessions')
                .update(sessionTotals(metrics))
                .eq('id', sessionId)
                .eq('organization_id', orgId)
                .eq('status', 'closed')
            recalculationFailed = Boolean(totalsError)
        }
        if (recalculationFailed) {
            console.error('[cloture] recalcul des totaux impossible après une correction', { sessionId })
            return { sessionId, success: true, emailSent: false, reason: 'Totaux à vérifier : recalcul impossible après une correction' }
        }
    }
```

- [ ] **Étape 4 : vérifier le succès**

Lancer en parallèle : `npx vitest run src/lib/actions/session-utils.test.ts src/lib/actions/sessions.test.ts` et `npm run typecheck`
Attendu : tout passe, y compris les 5 tests existants.

- [ ] **Étape 5 : commit**

```bash
git add src/lib/actions/session-utils.ts src/lib/actions/session-utils.test.ts
git commit -m "fix(caisse): totaux exacts si une correction croise la clôture"
```

---

### Tâche 5 : fenêtre de correction et bouton

**Fichiers :**
- Créer : `src/components/orders/EditVitrineSaleModal.tsx`
- Modifier : `src/components/orders/OrdersClient.tsx`
- Modifier : `src/app/(pâtisserie)/commandes/page.tsx`

**Interfaces :**
- Consomme : `corrigerVenteRapide` (tâche 3) et les fonctions de la tâche 2
- Produit : `EditVitrineSaleModal({ sale, products, currency, onClose, onSaved })`

Le projet n'a pas d'outil de test de composants React : la logique est testée en tâche 2, l'écran est vérifié à la main en tâche 7.

- [ ] **Étape 1 : créer la fenêtre**

```tsx
'use client'

import { useState, type CSSProperties } from 'react'
import { ArrowRight, Loader2, Minus, Plus, Trash2, X } from 'lucide-react'
import { toast } from 'sonner'
import { corrigerVenteRapide } from '@/lib/actions/vente-rapide-corrections'
import { PAYMENT_METHODS, type CanonicalPaymentMethod, type PaymentDetails } from '@/lib/domain/payments'
import {
  CORRECTION_REASON_MAX,
  describeCorrection,
  isMixedPayment,
  isValidCorrectionReason,
  primaryPaymentMethod,
  readSalePayment,
  type VenteRapideSnapshot,
} from '@/lib/domain/vente-rapide-correction'
import type { VitrineSaleTransaction } from './OrdersClient'

type Product = { id: string; name: string; selling_price: number; current_stock: number | null }
type Line = { key: string; itemId: string | null; productId: string | null; name: string; unitPrice: number; quantity: number }

interface Props {
  sale: VitrineSaleTransaction
  products: Product[]
  currency: string
  onClose: () => void
  onSaved: () => void
}

const control: CSSProperties = {
  minHeight: 48, borderRadius: 12, border: '1.5px solid var(--color-border)',
  background: 'var(--color-lift)', color: 'var(--color-text)', fontWeight: 700, cursor: 'pointer',
}
const iconButton: CSSProperties = { ...control, width: 48, display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 0 }
const label: CSSProperties = { display: 'block', fontWeight: 700, fontSize: '0.85rem', marginBottom: 8 }

export default function EditVitrineSaleModal({ sale, products, currency, onClose, onSaved }: Props) {
  const initialPayment = readSalePayment(sale)
  const [lines, setLines] = useState<Line[]>(() => (sale.transaction_items ?? []).map(item => ({
    key: item.id,
    itemId: item.id,
    productId: item.product_id,
    name: item.name ?? 'Article',
    unitPrice: Number(item.unit_price) || 0,
    quantity: Number(item.quantity) || 1,
  })))
  const [method, setMethod] = useState<CanonicalPaymentMethod | 'MIXTE'>(
    () => (isMixedPayment(sale) ? 'MIXTE' : primaryPaymentMethod(sale))
  )
  const [mixed, setMixed] = useState<Record<string, string>>(() => Object.fromEntries(
    PAYMENT_METHODS.map(m => [m, initialPayment[m] > 0 ? String(initialPayment[m]) : ''])
  ))
  const [reason, setReason] = useState('')
  const [error, setError] = useState('')
  const [saving, setSaving] = useState(false)

  const total = lines.reduce((sum, line) => sum + line.quantity * line.unitPrice, 0)
  const details: PaymentDetails = {}
  if (method === 'MIXTE') {
    for (const m of PAYMENT_METHODS) {
      const value = Number(mixed[m]) || 0
      if (value > 0) details[m] = value
    }
  } else if (total > 0) {
    details[method] = total
  }
  const paid = Object.values(details).reduce<number>((sum, value) => sum + (value ?? 0), 0)
  const fallbackMethod = method === 'MIXTE' ? primaryPaymentMethod(sale) : method

  const before: VenteRapideSnapshot = {
    amount: Number(sale.amount) || 0,
    payment_method: sale.payment_method ?? 'cash',
    payment_details: initialPayment,
    items: (sale.transaction_items ?? []).map(item => ({
      item_id: item.id, product_id: item.product_id, name: item.name ?? 'Article',
      quantity: Number(item.quantity) || 0, unit_price: Number(item.unit_price) || 0,
    })),
  }
  const after: VenteRapideSnapshot = {
    amount: total,
    payment_method: fallbackMethod,
    // À total nul, la répartition est vide : on affiche le moyen choisi.
    payment_details: details,
    items: lines.map(line => ({
      item_id: line.itemId, product_id: line.productId, name: line.name,
      quantity: line.quantity, unit_price: line.unitPrice,
    })),
  }
  const changes = describeCorrection(before, after, currency)
  const difference = total - before.amount
  const money = (value: number) => `${value.toLocaleString('fr-FR')} ${currency}`

  const setQuantity = (key: string, quantity: number) => {
    setError('')
    setLines(prev => prev.map(line => (line.key === key ? { ...line, quantity: Math.min(9999, Math.max(1, quantity)) } : line)))
  }

  const addProduct = (productId: string) => {
    const product = products.find(p => p.id === productId)
    if (!product) return
    setError('')
    setLines(prev => {
      const added = prev.find(line => !line.itemId && line.productId === productId)
      if (added) return prev.map(line => (line === added ? { ...line, quantity: Math.min(9999, line.quantity + 1) } : line))
      return [...prev, {
        key: `nouveau-${productId}`, itemId: null, productId, name: product.name,
        unitPrice: Number(product.selling_price) || 0, quantity: 1,
      }]
    })
  }

  const handleSave = async () => {
    if (lines.length === 0) return setError('La vente doit contenir au moins un produit.')
    if (paid !== total) return setError('La répartition des paiements doit être égale au total.')
    if (changes.length === 0) return setError('Aucun changement à enregistrer.')
    if (!isValidCorrectionReason(reason)) return setError('Indiquez un motif de 3 à 500 caractères.')
    if (!navigator.onLine) return setError('Connexion requise pour corriger une vente.')

    setSaving(true)
    setError('')
    try {
      const result = await corrigerVenteRapide({
        transactionId: sale.id,
        expectedCorrectedAt: sale.corrected_at ?? null,
        paymentMethod: fallbackMethod,
        paymentDetails: details,
        items: lines.map(line => (line.itemId
          ? { item_id: line.itemId, quantity: line.quantity }
          : { product_id: line.productId, quantity: line.quantity })),
        reason,
      })
      if ('error' in result) {
        setError(result.error)
        return
      }
      toast.success('Vente corrigée')
      onSaved()
    } catch {
      setError("La réponse n'est pas arrivée. Rechargez la page pour vérifier la vente avant de réessayer.")
    } finally {
      setSaving(false)
    }
  }

  return (
    <div style={{ position: 'fixed', inset: 0, zIndex: 100, display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 16 }}>
      <div style={{ position: 'absolute', inset: 0, background: 'rgba(45,27,14,0.6)' }} onClick={saving ? undefined : onClose} />
      <div
        role="dialog"
        aria-modal="true"
        aria-labelledby="edit-vitrine-title"
        onKeyDown={event => { if (event.key === 'Escape' && !saving) onClose() }}
        style={{ position: 'relative', width: '100%', maxWidth: 560, maxHeight: '90vh', overflowY: 'auto', background: 'var(--color-lift)', borderRadius: 24, padding: 24, boxShadow: 'var(--shadow-lg)' }}
      >
        <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 12, marginBottom: 20 }}>
          <div>
            <h3 id="edit-vitrine-title" style={{ margin: 0, fontSize: '1.2rem', fontWeight: 800 }}>
              Modifier la vente {sale.id.substring(0, 8).toUpperCase()}
            </h3>
            <p style={{ margin: '4px 0 0', color: 'var(--color-muted)', fontSize: '0.85rem' }}>
              {sale.created_at ? new Date(sale.created_at).toLocaleString('fr-FR', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) : '—'}
              {sale.creator_profile ? ` · ${sale.creator_profile.full_name}` : ''}
            </p>
          </div>
          <button type="button" autoFocus onClick={onClose} disabled={saving} aria-label="Fermer" style={iconButton}><X size={20} /></button>
        </div>

        <span style={label}>Produits</span>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
          {lines.map(line => (
            <div key={line.key} style={{ display: 'flex', alignItems: 'center', gap: 8, flexWrap: 'wrap', background: 'var(--color-well)', borderRadius: 12, padding: 10 }}>
              <div style={{ flex: '1 1 160px' }}>
                <div style={{ fontWeight: 700 }}>{line.name}</div>
                <div style={{ fontSize: '0.8rem', color: 'var(--color-muted)' }}>{money(line.unitPrice)}</div>
              </div>
              <button type="button" aria-label={`Diminuer la quantité de ${line.name}`} disabled={line.quantity <= 1} onClick={() => setQuantity(line.key, line.quantity - 1)} style={{ ...iconButton, opacity: line.quantity <= 1 ? 0.5 : 1 }}><Minus size={18} /></button>
              <span aria-live="polite" style={{ minWidth: 28, textAlign: 'center', fontWeight: 800 }}>{line.quantity}</span>
              <button type="button" aria-label={`Augmenter la quantité de ${line.name}`} onClick={() => setQuantity(line.key, line.quantity + 1)} style={iconButton}><Plus size={18} /></button>
              <button type="button" aria-label={`Retirer ${line.name}`} onClick={() => { setError(''); setLines(prev => prev.filter(l => l.key !== line.key)) }} style={{ ...iconButton, color: 'var(--color-error)' }}><Trash2 size={18} /></button>
            </div>
          ))}
        </div>
        <select aria-label="Ajouter un produit" value="" onChange={event => addProduct(event.target.value)} style={{ ...control, width: '100%', padding: '0 12px', marginTop: 8 }}>
          <option value="">+ Ajouter un produit</option>
          {products.map(product => (
            <option key={product.id} value={product.id}>{product.name} — {money(Number(product.selling_price) || 0)}</option>
          ))}
        </select>

        <span style={{ ...label, marginTop: 20 }}>Moyen de paiement</span>
        <div role="group" aria-label="Moyen de paiement" style={{ display: 'flex', flexWrap: 'wrap', gap: 8 }}>
          {[...PAYMENT_METHODS, 'MIXTE' as const].map(option => (
            <button
              key={option}
              type="button"
              aria-pressed={method === option}
              onClick={() => { setError(''); setMethod(option) }}
              style={{ ...control, padding: '0 14px', ...(method === option ? { background: 'var(--color-secondary)', borderColor: 'var(--color-secondary)', color: 'white' } : {}) }}
            >
              {option === 'MIXTE' ? 'Mixte' : option}
            </button>
          ))}
        </div>
        {method === 'MIXTE' && (
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(150px, 1fr))', gap: 8, marginTop: 12 }}>
            {PAYMENT_METHODS.map(m => (
              <label key={m} style={{ fontSize: '0.8rem', fontWeight: 700 }}>
                {m}
                <input
                  type="number" inputMode="decimal" min={0} value={mixed[m]}
                  onChange={event => { setError(''); setMixed(prev => ({ ...prev, [m]: event.target.value })) }}
                  style={{ ...control, width: '100%', padding: '0 12px', boxSizing: 'border-box', cursor: 'text' }}
                />
              </label>
            ))}
            <p style={{ gridColumn: '1 / -1', margin: 0, fontSize: '0.85rem', color: paid === total ? 'var(--color-success)' : 'var(--color-error)' }}>
              Réparti : {money(paid)} sur {money(total)}
            </p>
          </div>
        )}

        <label htmlFor="edit-vitrine-reason" style={{ ...label, marginTop: 20 }}>Motif (obligatoire)</label>
        <textarea
          id="edit-vitrine-reason" value={reason} maxLength={CORRECTION_REASON_MAX} rows={2}
          aria-describedby="edit-vitrine-error"
          placeholder="Ex. : le client a payé par Wave"
          onChange={event => { setError(''); setReason(event.target.value) }}
          style={{ ...control, width: '100%', padding: 12, boxSizing: 'border-box', fontWeight: 400, cursor: 'text', resize: 'vertical' }}
        />

        <div aria-live="polite" style={{ background: 'var(--color-well)', borderRadius: 12, padding: 14, marginTop: 16, fontSize: '0.9rem' }}>
          {changes.length === 0 ? 'Aucun changement pour le moment.' : changes.map(change => (
            <div key={change.label} style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: 6 }}>
              <strong>{change.label} :</strong> {change.before || '—'} <ArrowRight size={14} aria-label="devient" /> {change.after || '—'}
            </div>
          ))}
          {difference !== 0 && (
            <div style={{ marginTop: 8, fontWeight: 800 }}>
              {difference > 0 ? `À encaisser : ${money(difference)}` : `À rendre au client : ${money(-difference)}`}
            </div>
          )}
        </div>

        <p id="edit-vitrine-error" role="alert" style={{ minHeight: 22, margin: '12px 0', color: 'var(--color-error)', fontWeight: 700, fontSize: '0.85rem' }}>{error}</p>

        <div style={{ display: 'flex', gap: 12, flexWrap: 'wrap' }}>
          <button type="button" onClick={onClose} disabled={saving} style={{ ...control, flex: '1 1 140px' }}>Annuler</button>
          <button type="button" onClick={handleSave} disabled={saving} style={{ ...control, flex: '2 1 220px', display: 'flex', alignItems: 'center', justifyContent: 'center', gap: 8, background: 'var(--color-primary)', borderColor: 'var(--color-primary)', color: 'white' }}>
            {saving && <Loader2 size={18} className="animate-spin" aria-hidden="true" />}
            {saving ? 'Enregistrement…' : 'Enregistrer la correction'}
          </button>
        </div>
      </div>
    </div>
  )
}
```

- [ ] **Étape 2 : transmettre l'ouverture de la session**

Dans `src/app/(pâtisserie)/commandes/page.tsx`, à côté de `isSessionOpen={isSessionOpen}` :

```tsx
            sessionOpenedAt={openSession?.opened_at ?? null}
```

- [ ] **Étape 3 : brancher la liste**

Dans `OrdersClient.tsx` :

1. Ajouter `Pencil` à l'import `lucide-react`, puis :

```tsx
import EditVitrineSaleModal from './EditVitrineSaleModal'
import { canCorrectVenteRapide, isMixedPayment } from '@/lib/domain/vente-rapide-correction'
```

2. Dans `VitrineSaleTransaction`, ajouter :

```ts
    is_historical?: boolean | null
    corrected_at?: string | null
```

3. Ajouter la prop `sessionOpenedAt = null` et son type `sessionOpenedAt?: string | null;`, puis l'état :

```tsx
    const [vitrineToEdit, setVitrineToEdit] = useState<VitrineSaleTransaction | null>(null)
```

4. Dans `renderVitrineRow`, après `isDeleting` :

```tsx
        const canCorrect = canCorrectVenteRapide(tx, { roleSlug, sessionOpenedAt, isConsultationMode })
        const canDelete = roleSlug === 'gerant' || roleSlug === 'super_admin'
        // Un paiement mixte est stocké « cash » : on affiche sa vraie nature.
        const paymentLabel = isMixedPayment(tx) ? 'MIXTE' : tx.payment_method?.toUpperCase()
        const correctedBadge = tx.corrected_at ? (
            <span className="badge" style={{ background: 'var(--color-badge-warning-bg)', color: 'var(--color-badge-warning-text)' }}>Corrigée</span>
        ) : null
        const editButton = canCorrect ? (
            <button
                type="button"
                onClick={() => setVitrineToEdit(tx)}
                className="btn-secondary"
                disabled={isDeleting}
                aria-label={`Modifier la vente ${shortId}`}
                title="Modifier la vente"
                style={{ width: '48px', height: '48px', minHeight: '48px', borderRadius: '50%', display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 0 }}
            >
                <Pencil size={18} aria-hidden="true" />
            </button>
        ) : null
```

5. Remplacer les deux `{tx.payment_method?.toUpperCase()}` de cette fonction par `{paymentLabel}`.
6. Vue mobile : placer `{correctedBadge}` après le badge de paiement. Entourer le bouton « Supprimer » d'un `<div style={{ display: 'flex', gap: '8px', alignItems: 'center' }}>` qui commence par `{editButton}`.
7. Vue bureau : placer `{correctedBadge}` sous la référence, dans la cellule Réf. Remplacer la condition de la cellule Actions :

```tsx
                    <div style={{ width: '112px', display: 'flex', justifyContent: 'center', alignItems: 'center', gap: '8px' }}>
                        {editButton}
                        {canDelete && (
                            <button
                                onClick={() => setVitrineToDelete({ id: tx.id, amount: Number(tx.amount), clientName: tx.client_name })}
                                className="btn-secondary"
                                disabled={isDeleting}
                                aria-label={`Supprimer la vente ${shortId}`}
                                style={{ color: 'var(--color-error)', minHeight: '36px', width: '36px', height: '36px', borderRadius: '50%', display: 'flex', alignItems: 'center', justifyContent: 'center', background: 'var(--color-badge-danger-bg)', border: 'none', padding: 0 }}
                            >
                                <Trash2 size={16} />
                            </button>
                        )}
                        {!canCorrect && !canDelete && <span style={{ color: 'var(--color-muted)' }}>—</span>}
                    </div>
```

8. Dans `renderVitrineHeader`, passer la colonne Action de `60px` à `112px`.
9. Avant « MODAL CRÉATION COMMANDE » :

```tsx
            {vitrineToEdit && (
                <EditVitrineSaleModal
                    key={vitrineToEdit.id}
                    sale={vitrineToEdit}
                    products={products}
                    currency={currency}
                    onClose={() => setVitrineToEdit(null)}
                    onSaved={() => {
                        setVitrineToEdit(null)
                        // Recharge avec les filtres actifs ; la revalidation serveur
                        // seule rétablirait la liste non filtrée.
                        loadVitrineSales(1, true)
                    }}
                />
            )}
```

- [ ] **Étape 4 : vérifier**

Lancer en parallèle : `npx vitest run src/lib/domain/vente-rapide-correction.test.ts`, `npm run typecheck` et `npx eslint src/components/orders/EditVitrineSaleModal.tsx src/components/orders/OrdersClient.tsx`
Attendu : tests verts, aucune nouvelle erreur par rapport à la branche de départ.

- [ ] **Étape 5 : commit**

```bash
git add src/components/orders/EditVitrineSaleModal.tsx src/components/orders/OrdersClient.tsx "src/app/(pâtisserie)/commandes/page.tsx"
git commit -m "feat(commandes): fenêtre de correction des ventes rapides"
```

---

### Tâche 6 : historique des corrections

**Fichiers :**
- Créer : `src/components/orders/VenteRapideCorrectionsList.tsx`
- Créer : `src/components/orders/AuditTabs.tsx`
- Modifier : `src/app/(pâtisserie)/commandes/audit/page.tsx`

**Interfaces :**
- Consomme : `getVenteRapideCorrections`, `VenteRapideCorrectionEntry` (tâche 3) et `describeCorrection` (tâche 2)
- Produit : `AuditTabs({ deletions, corrections })`

- [ ] **Étape 1 : créer la liste**

```tsx
'use client'

import { useState } from 'react'
import { ArrowRight } from 'lucide-react'
import { toast } from 'sonner'
import { getVenteRapideCorrections, type VenteRapideCorrectionEntry } from '@/lib/actions/vente-rapide-corrections'
import { describeCorrection } from '@/lib/domain/vente-rapide-correction'

const PAGE_SIZE = 30

export default function VenteRapideCorrectionsList({ initialEntries, initialCount, initialHasMore, currency }: {
  initialEntries: VenteRapideCorrectionEntry[]
  initialCount: number
  initialHasMore: boolean
  currency: string
}) {
  const [entries, setEntries] = useState(initialEntries)
  const [page, setPage] = useState(1)
  const [hasMore, setHasMore] = useState(initialHasMore)
  const [loading, setLoading] = useState(false)

  const loadMore = async () => {
    setLoading(true)
    try {
      const result = await getVenteRapideCorrections({ page: page + 1, pageSize: PAGE_SIZE })
      if ('error' in result) {
        toast.error(result.error)
        return
      }
      setEntries(prev => {
        const known = new Set(prev.map(entry => entry.id))
        return [...prev, ...result.entries.filter(entry => !known.has(entry.id))]
      })
      setHasMore(result.hasMore)
      setPage(page + 1)
    } catch {
      toast.error("L'historique des corrections est indisponible.")
    } finally {
      setLoading(false)
    }
  }

  return (
    <div style={{ maxWidth: 960, margin: '0 auto', padding: '24px 16px 80px' }}>
      <h1 style={{ fontSize: '1.5rem', fontWeight: 800, marginBottom: 4 }}>Corrections des ventes rapides</h1>
      <p style={{ color: 'var(--color-muted)', marginBottom: 24 }}>
        {initialCount} correction{initialCount > 1 ? 's' : ''} enregistrée{initialCount > 1 ? 's' : ''}
      </p>
      <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
        {entries.map(entry => (
          <article key={entry.id} style={{ border: '1.5px solid var(--color-border)', borderRadius: 16, padding: 16, background: 'var(--color-lift)' }}>
            <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap', alignItems: 'center' }}>
              <strong>{entry.reference_code}</strong>
              <span style={{ color: 'var(--color-muted)', fontSize: '0.85rem' }}>
                par {entry.corrected_by_name} · {new Date(entry.created_at).toLocaleString('fr-FR')}
              </span>
            </div>
            <ul style={{ listStyle: 'none', padding: 0, margin: '10px 0' }}>
              {describeCorrection(entry.before_snapshot, entry.after_snapshot, currency).map(change => (
                <li key={change.label} style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: 6, fontSize: '0.9rem' }}>
                  <strong>{change.label} :</strong> {change.before} <ArrowRight size={14} aria-label="devient" /> {change.after}
                </li>
              ))}
            </ul>
            <p style={{ margin: 0, fontSize: '0.9rem' }}>Motif : {entry.reason}</p>
          </article>
        ))}
        {entries.length === 0 && (
          <p style={{ textAlign: 'center', color: 'var(--color-muted)', padding: '40px 0' }}>Aucune correction enregistrée.</p>
        )}
      </div>
      {hasMore && (
        <button type="button" onClick={loadMore} disabled={loading} style={{ display: 'block', minHeight: 48, margin: '24px auto 0', padding: '0 24px', borderRadius: 999, border: '1.5px solid var(--color-border)', background: 'var(--color-lift)', fontWeight: 700, cursor: 'pointer' }}>
          {loading ? 'Chargement…' : 'Charger plus'}
        </button>
      )}
    </div>
  )
}
```

- [ ] **Étape 2 : créer les onglets**

```tsx
'use client'

import { useState, type ReactNode } from 'react'

export default function AuditTabs({ deletions, corrections }: { deletions: ReactNode; corrections: ReactNode }) {
  const [tab, setTab] = useState<'deletions' | 'corrections'>('deletions')
  const options = [
    { id: 'deletions' as const, label: 'Suppressions' },
    { id: 'corrections' as const, label: 'Corrections' },
  ]

  return (
    <>
      <div role="group" aria-label="Type d'historique" style={{ display: 'flex', gap: 8, maxWidth: 960, margin: '0 auto', padding: '24px 16px 0' }}>
        {options.map(option => {
          const active = tab === option.id
          return (
            <button key={option.id} type="button" aria-pressed={active} onClick={() => setTab(option.id)}
              style={{
                minHeight: 48, padding: '0 20px', borderRadius: 999, fontWeight: 700, cursor: 'pointer',
                border: '1.5px solid var(--color-border)',
                background: active ? 'var(--color-secondary)' : 'var(--color-lift)',
                color: active ? 'white' : 'var(--color-text)',
              }}>
              {option.label}
            </button>
          )
        })}
      </div>
      <div hidden={tab !== 'deletions'}>{deletions}</div>
      <div hidden={tab !== 'corrections'}>{corrections}</div>
    </>
  )
}
```

- [ ] **Étape 3 : modifier la page**

Dans `audit/page.tsx`, ajouter les imports :

```tsx
import AuditTabs from '@/components/orders/AuditTabs'
import VenteRapideCorrectionsList from '@/components/orders/VenteRapideCorrectionsList'
import { getVenteRapideCorrections } from '@/lib/actions/vente-rapide-corrections'
```

Remplacer `.select('role_slug')` par `.select('role_slug, organizations(currency_symbol)')`, puis le `return` final par :

```tsx
    const deletions = (
        <OrderAuditClient
            initialEntries={result.entries}
            initialCount={result.count}
            initialHasMore={result.hasMore}
        />
    )
    if (profile.role_slug === 'vendeur') return deletions

    const organization = Array.isArray(profile.organizations) ? profile.organizations[0] : profile.organizations
    const corrections = await getVenteRapideCorrections({ page: 1, pageSize: 30 })

    return (
        <AuditTabs
            deletions={deletions}
            corrections={'error' in corrections ? (
                <p role="alert" style={{ padding: '32px', textAlign: 'center', color: 'var(--color-error)' }}>{corrections.error}</p>
            ) : (
                <VenteRapideCorrectionsList
                    initialEntries={corrections.entries}
                    initialCount={corrections.count}
                    initialHasMore={corrections.hasMore}
                    currency={organization?.currency_symbol ?? 'FCFA'}
                />
            )}
        />
    )
```

- [ ] **Étape 4 : vérifier**

Lancer en parallèle : `npm run typecheck` et `npx eslint src/components/orders/AuditTabs.tsx src/components/orders/VenteRapideCorrectionsList.tsx "src/app/(pâtisserie)/commandes/audit/page.tsx"`
Attendu : aucune nouvelle erreur.

- [ ] **Étape 5 : commit**

```bash
git add src/components/orders/AuditTabs.tsx src/components/orders/VenteRapideCorrectionsList.tsx "src/app/(pâtisserie)/commandes/audit/page.tsx"
git commit -m "feat(commandes): historique des corrections de ventes rapides"
```

---

### Tâche 7 : vérification et mise en production

- [ ] **Étape 1 : contrôle complet**

Lancer en parallèle `npm run test`, `npm run typecheck` et `npm run lint`, puis `npm run build` seul, car il est plus lourd. Attendu : aucun nouvel échec. Signaler à part toute dette existante.

- [ ] **Étape 2 : revue**

Utiliser `superpowers:requesting-code-review`, avec une attention particulière à l'argent, au stock et au cloisonnement entre pâtisseries.

- [ ] **Étape 3 : demander l'accord pour la production**

Présenter la migration et les résultats des tests SQL. **S'arrêter jusqu'à un accord explicite.** Cette demande couvre aussi la nouvelle policy RLS.

- [ ] **Étape 4 : appliquer la migration, puis la contrôler**

Appliquer uniquement `20261229200000_corriger_vente_rapide.sql`, puis vérifier en lecture seule :

```sql
SELECT to_regclass('public.vente_rapide_corrections') IS NOT NULL AS table_ok,
       (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.vente_rapide_corrections'::regclass) AS rls_ok,
       has_function_privilege('anon', 'public.corriger_vente_rapide_atomic(uuid,timestamptz,jsonb,text,jsonb,text)', 'EXECUTE') AS anon_execute,
       has_table_privilege('authenticated', 'public.vente_rapide_corrections', 'INSERT,UPDATE,DELETE') AS ecriture_directe;
```

Attendu : `true, true, false, false`. L'ancien code continue de fonctionner, car la migration ne fait qu'ajouter.

- [ ] **Étape 5 : vérifier l'écran sur la pâtisserie de démonstration « test2 »**

Avec l'accord de l'utilisateur, car ces ventes sont écrites en production, et jamais sur une vraie pâtisserie. L'utilisateur se connecte lui-même.

1. Vendeur : corriger Espèces → Wave. La mention « Corrigée » apparaît, l'heure et la référence restent identiques.
2. Vendeur : remplacer un produit. Contrôler le total, le montant à encaisser et les deux stocks.
3. Saisir un paiement mixte incomplet, puis complet. Le premier est refusé, le second s'affiche « MIXTE ».
4. Ouvrir la même vente dans deux onglets. La seconde correction demande de recharger.
5. Gérant : retrouver les corrections dans l'historique. Vendeur : l'onglet « Corrections » est absent.
6. Clôturer. Les totaux correspondent aux ventes corrigées et le crayon disparaît.
7. Refaire les points 1 et 5 en largeur mobile (375 px).

- [ ] **Étape 6 : livrer**

Utiliser `superpowers:finishing-a-development-branch`. Le push, la PR et le déploiement restent soumis à l'accord de l'utilisateur. Remettre ensuite la base de test en pause.

**Retour arrière :** redéployer la version précédente du code suffit. Garder la colonne et la table, pour ne pas perdre l'historique.
