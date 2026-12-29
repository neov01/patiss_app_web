-- ============================================================
-- Migration : 20261229220000_remboursements_caisse
-- Objectif  : Enregistrer les remboursements de caisse, reliés à leur vente,
--             sans jamais dépasser le montant encaissé.
-- Retour arrière : supabase/rollbacks/20261229220000_remboursements_caisse.down.sql
-- ============================================================

-- 1. Autoriser le libellé REMBOURSEMENT en conservant les valeurs déjà en place :
--    un autre chantier peut avoir étendu cette même contrainte entre-temps.
DO $$
DECLARE
  v_labels TEXT[];
BEGIN
  SELECT array_agg(DISTINCT m[1])
  INTO v_labels
  FROM pg_constraint c,
       regexp_matches(pg_get_constraintdef(c.oid), '''([^'']+)''', 'g') AS m
  WHERE c.conrelid = 'public.transactions'::regclass
    AND c.conname = 'transactions_label_type_check';

  IF v_labels IS NULL THEN
    RAISE EXCEPTION 'Contrainte transactions_label_type_check introuvable : migration interrompue';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_labels) AS l WHERE l !~ '^[A-Z_]+$') THEN
    RAISE EXCEPTION 'Contrainte transactions_label_type_check illisible : %', v_labels;
  END IF;

  IF NOT 'REMBOURSEMENT' = ANY (v_labels) THEN
    ALTER TABLE public.transactions DROP CONSTRAINT transactions_label_type_check;
    -- Forme ARRAY['A', 'B'] : relisible par une migration suivante ou le retour arrière.
    EXECUTE 'ALTER TABLE public.transactions ADD CONSTRAINT transactions_label_type_check CHECK (label_type = ANY (ARRAY['
      || (SELECT string_agg(quote_literal(l), ', ') FROM unnest(v_labels || 'REMBOURSEMENT'::text) AS l)
      || ']))';
  END IF;
END $$;

-- 2. Lien vers la vente d'origine et motif
ALTER TABLE public.transactions
  ADD COLUMN refund_of_transaction_id UUID,
  ADD COLUMN refund_reason TEXT;

-- NO ACTION : une vente remboursée ne peut pas disparaître seule. La purge d'une
-- commande supprime la vente et son remboursement ensemble (même order_id).
ALTER TABLE public.transactions
  ADD CONSTRAINT transactions_refund_of_transaction_id_fkey
  FOREIGN KEY (refund_of_transaction_id) REFERENCES public.transactions(id);

ALTER TABLE public.transactions
  ADD CONSTRAINT transactions_refund_coherent_check CHECK (
    CASE WHEN label_type = 'REMBOURSEMENT' THEN
      refund_of_transaction_id IS NOT NULL
      AND refund_reason IS NOT NULL
      AND char_length(btrim(refund_reason)) BETWEEN 3 AND 500
      AND amount < 0
    ELSE
      refund_of_transaction_id IS NULL AND refund_reason IS NULL
    END
  );

CREATE INDEX idx_transactions_refund_of
  ON public.transactions (refund_of_transaction_id)
  WHERE refund_of_transaction_id IS NOT NULL;

COMMENT ON COLUMN public.transactions.refund_of_transaction_id IS
  'Vente remboursée. Renseigné uniquement pour label_type = REMBOURSEMENT.';

-- 3. Une vente ne peut pas passer sous le montant déjà remboursé, quel que soit le
--    chemin (correction de vente rapide, modification d'un paiement de commande).
CREATE FUNCTION public.guard_refunded_transaction()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_refunded NUMERIC;
BEGIN
  IF 'REMBOURSEMENT' IN (OLD.label_type, NEW.label_type) THEN
    RAISE EXCEPTION 'Un remboursement enregistré ne peut pas être modifié.' USING ERRCODE = 'PR009';
  END IF;

  IF NEW.amount < OLD.amount THEN
    SELECT COALESCE(-sum(amount), 0) INTO v_refunded
    FROM public.transactions
    WHERE refund_of_transaction_id = OLD.id;

    IF NEW.amount < v_refunded THEN
      RAISE EXCEPTION 'Cette vente a déjà été remboursée de %. Son montant ne peut pas descendre en dessous.', v_refunded
        USING ERRCODE = 'PR009';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.guard_refunded_transaction() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER trg_guard_refunded_transaction
  BEFORE UPDATE OF amount, label_type ON public.transactions
  FOR EACH ROW
  WHEN (OLD.amount IS DISTINCT FROM NEW.amount OR OLD.label_type IS DISTINCT FROM NEW.label_type)
  EXECUTE FUNCTION public.guard_refunded_transaction();

-- 4. RLS : pas d'insertion directe d'un remboursement. Policy restrictive : elle
--    s'ajoute à transactions_insert sans la modifier.
CREATE POLICY "transactions_insert_sans_remboursement" ON public.transactions
  AS RESTRICTIVE FOR INSERT
  WITH CHECK (label_type <> 'REMBOURSEMENT');

-- 5. Seul chemin d'écriture d'un remboursement
CREATE FUNCTION public.rembourser_transaction_atomic(
  p_refund_id       UUID,
  p_transaction_id  UUID,
  p_amount          NUMERIC,
  p_payment_method  TEXT,
  p_reason          TEXT
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c_methods CONSTANT TEXT[] := ARRAY['Espèces', 'Orange Money', 'Wave', 'MTN MOMO', 'Moov Money'];
  v_actor_id  UUID := auth.uid();
  v_org_id    UUID;
  v_role      TEXT;
  v_order_id  UUID;
  v_status    TEXT;
  v_tx        public.transactions%ROWTYPE;
  v_existing  public.transactions%ROWTYPE;
  v_reason    TEXT := btrim(COALESCE(p_reason, ''));
  v_refunded  NUMERIC;
  v_points    INTEGER;
BEGIN
  SELECT organization_id, role_slug INTO v_org_id, v_role
  FROM public.profiles
  WHERE id = v_actor_id AND is_active = true;

  IF v_org_id IS NULL OR v_role IS NULL OR v_role NOT IN ('gerant', 'super_admin') THEN
    RAISE EXCEPTION 'Seul un gérant peut rembourser une vente.' USING ERRCODE = 'PR001';
  END IF;

  IF p_refund_id IS NULL OR p_amount IS NULL OR p_amount <= 0 OR p_amount = 'NaN'::numeric THEN
    RAISE EXCEPTION 'Le montant du remboursement est invalide.' USING ERRCODE = 'PR002';
  END IF;
  IF p_payment_method IS NULL OR p_payment_method <> ALL (c_methods) THEN
    RAISE EXCEPTION 'Le moyen de paiement est invalide.' USING ERRCODE = 'PR003';
  END IF;
  IF char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION 'Le motif doit contenir entre 3 et 500 caractères.' USING ERRCODE = 'PR004';
  END IF;

  -- FOR SHARE : une clôture simultanée attend la fin du remboursement.
  PERFORM 1 FROM public.sales_sessions
  WHERE organization_id = v_org_id AND status = 'open'
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'La caisse est fermée. Ouvrez une session avant de rembourser.' USING ERRCODE = 'PR005';
  END IF;

  -- Commande verrouillée avant la vente, comme dans les autres RPC.
  SELECT order_id INTO v_order_id
  FROM public.transactions
  WHERE id = p_transaction_id AND organization_id = v_org_id;

  IF v_order_id IS NOT NULL THEN
    SELECT status INTO v_status
    FROM public.orders
    WHERE id = v_order_id AND organization_id = v_org_id AND deleted_at IS NULL
    FOR SHARE;
    IF NOT FOUND OR v_status IS NULL OR v_status NOT IN ('delivered', 'completed', 'cancelled') THEN
      RAISE EXCEPTION 'Cette commande est encore en cours. Livrez-la ou annulez-la avant de rembourser.'
        USING ERRCODE = 'PR006';
    END IF;
  END IF;

  -- Verrou sur la vente : deux remboursements simultanés passent l'un après l'autre.
  SELECT * INTO v_tx
  FROM public.transactions
  WHERE id = p_transaction_id
    AND organization_id = v_org_id
    AND label_type IN ('ACOMPTE', 'SOLDE', 'VENTE_DIRECTE')
    AND amount > 0
    AND is_historical = false
    AND deleted_at IS NULL
    AND order_id IS NOT DISTINCT FROM v_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Vente introuvable ou non remboursable.' USING ERRCODE = 'PR007';
  END IF;

  -- Même identifiant rejoué (double clic, réseau) : un seul remboursement.
  SELECT * INTO v_existing FROM public.transactions WHERE id = p_refund_id;
  IF FOUND THEN
    IF v_existing.refund_of_transaction_id = v_tx.id AND v_existing.amount = -p_amount THEN
      RETURN v_existing.id;
    END IF;
    RAISE EXCEPTION 'Ce remboursement existe déjà avec d''autres informations.' USING ERRCODE = 'PR002';
  END IF;

  SELECT COALESCE(-sum(amount), 0) INTO v_refunded
  FROM public.transactions
  WHERE refund_of_transaction_id = v_tx.id;

  IF p_amount > v_tx.amount - v_refunded THEN
    RAISE EXCEPTION 'Le remboursement dépasse le montant restant (%).', v_tx.amount - v_refunded
      USING ERRCODE = 'PR008';
  END IF;

  -- payment_details négatif et en libellé canonique : il fait foi dans les calculs.
  INSERT INTO public.transactions (
    id, organization_id, order_id, customer_id, client_name, amount,
    payment_method, payment_details, label_type, created_by,
    refund_of_transaction_id, refund_reason
  ) VALUES (
    p_refund_id, v_org_id, v_tx.order_id, v_tx.customer_id, v_tx.client_name, -p_amount,
    public.normalize_payment_method(p_payment_method),
    jsonb_build_object(p_payment_method, -p_amount),
    'REMBOURSEMENT', v_actor_id, v_tx.id, v_reason
  );

  -- Seules les ventes encaissées en caisse (avec des lignes) ont crédité des points.
  v_points := floor((v_tx.amount - v_refunded) / 1000)::INTEGER
            - floor((v_tx.amount - v_refunded - p_amount) / 1000)::INTEGER;
  IF v_tx.customer_id IS NOT NULL AND v_points > 0 AND EXISTS (
    SELECT 1 FROM public.transaction_items WHERE transaction_id = v_tx.id
  ) THEN
    UPDATE public.customers
    SET loyalty_points = GREATEST(0, COALESCE(loyalty_points, 0) - v_points),
        lifetime_points = GREATEST(0, COALESCE(lifetime_points, 0) - v_points)
    WHERE id = v_tx.customer_id AND organization_id = v_org_id;
  END IF;

  RETURN p_refund_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.rembourser_transaction_atomic(UUID, UUID, NUMERIC, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rembourser_transaction_atomic(UUID, UUID, NUMERIC, TEXT, TEXT) TO authenticated;
