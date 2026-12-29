-- Retour arrière : rétablit l'état lu en production le 2026-12-29.
-- ATTENTION : rouvre les droits que la migration ferme. En dernier recours seulement.
DROP POLICY IF EXISTS "profiles_insert" ON public.profiles;
CREATE POLICY "profiles_insert" ON public.profiles FOR INSERT WITH CHECK (public.is_super_admin() OR ((public.get_user_role() = 'gerant') AND (role_slug = ANY (ARRAY['vendeur', 'patissier']))));
DROP POLICY IF EXISTS "profiles_update" ON public.profiles;
CREATE POLICY "profiles_update" ON public.profiles FOR UPDATE USING (public.is_super_admin() OR ((public.get_user_role() = 'gerant') AND (organization_id = public.get_user_organization_id())) OR (id = auth.uid()));
DROP POLICY IF EXISTS "profiles_delete" ON public.profiles;
CREATE POLICY "profiles_delete" ON public.profiles FOR DELETE USING (public.is_super_admin() OR ((public.get_user_role() = 'gerant') AND (organization_id = public.get_user_organization_id()) AND (id <> auth.uid())));
DROP FUNCTION IF EXISTS public.est_gerant_actif_de(UUID);
CREATE OR REPLACE FUNCTION public.handle_new_user() RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, role_slug)
  VALUES (NEW.id, COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.email), COALESCE(NEW.raw_user_meta_data->>'role_slug', 'gerant'));
  RETURN NEW;
END $$;
GRANT ALL ON public.profiles TO anon, authenticated;
