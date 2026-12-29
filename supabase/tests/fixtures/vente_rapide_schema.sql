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
