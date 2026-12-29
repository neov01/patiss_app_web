-- Écritures sur public.profiles : qui peut modifier quoi.
-- Les clients service_role (création d'employé, sessions kiosque) ne passent pas par le RLS.

-- Vrai si l'appelant est un gérant actif de l'organisation donnée.
CREATE OR REPLACE FUNCTION public.est_gerant_actif_de(p_org UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid()
      AND role_slug = 'gerant'
      AND is_active IS TRUE
      AND organization_id = p_org
  );
$$;
REVOKE ALL ON FUNCTION public.est_gerant_actif_de(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.est_gerant_actif_de(UUID) TO authenticated, service_role;

DROP POLICY IF EXISTS "profiles_insert" ON public.profiles;
CREATE POLICY "profiles_insert" ON public.profiles
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_super_admin()
    OR (public.est_gerant_actif_de(organization_id) AND role_slug IN ('vendeur', 'patissier'))
  );

-- USING porte sur la ligne avant modification, WITH CHECK sur la ligne après.
DROP POLICY IF EXISTS "profiles_update" ON public.profiles;
CREATE POLICY "profiles_update" ON public.profiles
  FOR UPDATE TO authenticated
  USING (
    public.is_super_admin()
    OR (public.est_gerant_actif_de(organization_id) AND role_slug IN ('gerant', 'vendeur', 'patissier'))
  )
  WITH CHECK (
    public.is_super_admin()
    OR (public.est_gerant_actif_de(organization_id) AND role_slug IN ('gerant', 'vendeur', 'patissier'))
  );

DROP POLICY IF EXISTS "profiles_delete" ON public.profiles;
CREATE POLICY "profiles_delete" ON public.profiles
  FOR DELETE TO authenticated
  USING (
    public.is_super_admin()
    OR (
      public.est_gerant_actif_de(organization_id)
      AND role_slug IN ('gerant', 'vendeur', 'patissier')
      AND id <> auth.uid()
    )
  );

-- Le rôle n'est jamais lu dans les métadonnées du compte : elles viennent de
-- l'appelant. Les actions serveur fixent ensuite le rôle et l'organisation.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, role_slug)
  VALUES (NEW.id, COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.email), 'vendeur');
  RETURN NEW;
END;
$$;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.profiles FROM anon;
REVOKE TRUNCATE, REFERENCES, TRIGGER ON public.profiles FROM authenticated;
