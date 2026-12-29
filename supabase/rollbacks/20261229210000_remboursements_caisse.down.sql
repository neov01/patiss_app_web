-- Migration inverse de 20261229210000_remboursements_caisse
-- Avant d'exécuter : redéployer le code sans remboursement.
-- S'arrête si des remboursements existent : ce sont des mouvements d'argent réels,
-- à traiter à la main avant tout retour arrière.
DO $$
DECLARE
  v_labels TEXT[];
BEGIN
  IF EXISTS (SELECT 1 FROM public.transactions WHERE label_type = 'REMBOURSEMENT') THEN
    RAISE EXCEPTION 'Des remboursements existent : retour arrière interrompu';
  END IF;

  DROP FUNCTION public.rembourser_transaction_atomic(UUID, UUID, NUMERIC, TEXT, TEXT);
  DROP POLICY "transactions_insert_sans_remboursement" ON public.transactions;
  DROP TRIGGER trg_guard_refunded_transaction ON public.transactions;
  DROP FUNCTION public.guard_refunded_transaction();
  ALTER TABLE public.transactions
    DROP CONSTRAINT transactions_refund_coherent_check,
    DROP COLUMN refund_of_transaction_id,
    DROP COLUMN refund_reason;

  SELECT array_agg(DISTINCT m[1]) INTO v_labels
  FROM pg_constraint c,
       regexp_matches(pg_get_constraintdef(c.oid), '''([^'']+)''', 'g') AS m
  WHERE c.conrelid = 'public.transactions'::regclass
    AND c.conname = 'transactions_label_type_check'
    AND m[1] <> 'REMBOURSEMENT';
  ALTER TABLE public.transactions DROP CONSTRAINT transactions_label_type_check;
  EXECUTE 'ALTER TABLE public.transactions ADD CONSTRAINT transactions_label_type_check CHECK (label_type = ANY (ARRAY['
    || (SELECT string_agg(quote_literal(l), ', ') FROM unnest(v_labels) AS l)
    || ']))';
END $$;
