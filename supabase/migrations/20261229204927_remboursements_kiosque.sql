-- ============================================================
-- Migration : 20261229204927_remboursements_kiosque
-- Objectif  : Autoriser le remboursement par un gérant en session kiosque,
--             pour qui auth.uid() est NULL. Même convention que
--             corriger_vente_rapide_atomic et soft_delete_order_atomic.
-- Seule la vérification de l'acteur change par rapport à la version précédente.
-- Retour arrière : supabase/rollbacks/20261229204927_remboursements_kiosque.down.sql
-- ============================================================

DROP FUNCTION public.rembourser_transaction_atomic(UUID, UUID, NUMERIC, TEXT, TEXT);

CREATE FUNCTION public.rembourser_transaction_atomic(
  p_refund_id       UUID,
  p_transaction_id  UUID,
  p_amount          NUMERIC,
  p_payment_method  TEXT,
  p_reason          TEXT,
  p_actor_id        UUID DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c_methods CONSTANT TEXT[] := ARRAY['Espèces', 'Orange Money', 'Wave', 'MTN MOMO', 'Moov Money'];
  v_actor_id  UUID := COALESCE(auth.uid(), p_actor_id);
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
  -- Un gérant en session kiosque n'a pas de compte Supabase actif : le serveur
  -- (service_role) transmet son profil après vérification du jeton signé.
  IF auth.uid() IS NOT NULL AND p_actor_id IS NOT NULL AND p_actor_id <> auth.uid() THEN
    RAISE EXCEPTION 'Seul un gérant peut rembourser une vente.' USING ERRCODE = 'PR001';
  END IF;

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

REVOKE EXECUTE ON FUNCTION public.rembourser_transaction_atomic(UUID, UUID, NUMERIC, TEXT, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rembourser_transaction_atomic(UUID, UUID, NUMERIC, TEXT, TEXT, UUID) TO authenticated, service_role;
