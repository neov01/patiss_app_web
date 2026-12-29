-- BASE DE TEST UNIQUEMENT, à exécuter dans une transaction annulée.
-- État de public.profiles lu en production le 2026-12-29 ; sert aussi de retour arrière de référence.
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
CREATE POLICY profiles_select ON public.profiles FOR SELECT USING ((id = auth.uid()) OR public.is_super_admin() OR ((organization_id IS NOT NULL) AND (organization_id = public.get_user_organization_id())));
CREATE POLICY profiles_insert ON public.profiles FOR INSERT WITH CHECK (public.is_super_admin() OR ((public.get_user_role() = 'gerant') AND (role_slug = ANY (ARRAY['vendeur', 'patissier']))));
CREATE POLICY profiles_update ON public.profiles FOR UPDATE USING (public.is_super_admin() OR ((public.get_user_role() = 'gerant') AND (organization_id = public.get_user_organization_id())) OR (id = auth.uid()));
CREATE POLICY profiles_delete ON public.profiles FOR DELETE USING (public.is_super_admin() OR ((public.get_user_role() = 'gerant') AND (organization_id = public.get_user_organization_id()) AND (id <> auth.uid())));
CREATE FUNCTION public.handle_new_user() RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, role_slug)
  VALUES (NEW.id, COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.email), COALESCE(NEW.raw_user_meta_data->>'role_slug', 'gerant'));
  RETURN NEW;
END $$;
CREATE TRIGGER trg_on_auth_user_created AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();
