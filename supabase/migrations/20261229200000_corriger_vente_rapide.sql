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
