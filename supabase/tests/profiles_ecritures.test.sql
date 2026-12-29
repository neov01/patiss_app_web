-- supabase/tests/profiles_ecritures.test.sql
-- BASE DE TEST UNIQUEMENT. Dans une même transaction annulée :
--   BEGIN; fixtures/profiles_production.sql; la migration; ce fichier; ROLLBACK;
-- Succès = « TOUS LES TESTS OK ». « ok:N » = accepté, N lignes ; sinon code SQLSTATE.
CREATE FUNCTION pg_temp.essais() RETURNS TABLE(essai TEXT, attendu TEXT, obtenu TEXT) LANGUAGE plpgsql AS $t$
DECLARE
  a UUID := gen_random_uuid(); b UUID := gen_random_uuid();
  sa UUID := gen_random_uuid(); sa2 UUID := gen_random_uuid(); g UUID := gen_random_uuid(); g2 UUID := gen_random_uuid();
  gs UUID := gen_random_uuid(); v UUID := gen_random_uuid(); e UUID := gen_random_uuid(); x UUID := gen_random_uuid();
  r RECORD; n INTEGER; u UUID;
BEGIN
  INSERT INTO public.organizations (id, name) VALUES (a, 'Org A'), (b, 'Org B');
  FOREACH u IN ARRAY ARRAY[sa, sa2, g, g2, gs, v, e] LOOP
    INSERT INTO auth.users (id, email) VALUES (u, u || '@test.local');
  END LOOP;
  INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES (x, x || '@test.local', '{"role_slug":"super_admin","full_name":"Inscrit"}');
  INSERT INTO public.profiles (id, organization_id, full_name, role_slug, is_active) VALUES
    (sa, b, 'SA', 'super_admin', true), (sa2, a, 'SA2', 'super_admin', true), (g, a, 'G', 'gerant', true),
    (g2, a, 'G2', 'gerant', true), (gs, a, 'GS', 'gerant', false), (v, a, 'V', 'vendeur', true), (e, b, 'E', 'vendeur', true)
  ON CONFLICT (id) DO UPDATE SET organization_id = EXCLUDED.organization_id, full_name = EXCLUDED.full_name,
    role_slug = EXCLUDED.role_slug, is_active = EXCLUDED.is_active;

  essai := 'inscription : rôle des métadonnées ignoré'; attendu := 'vendeur/sans org/Inscrit';
  SELECT role_slug || '/' || COALESCE(organization_id::text, 'sans org') || '/' || full_name INTO obtenu FROM public.profiles WHERE id = x;
  RETURN NEXT;

  FOR r IN SELECT * FROM (VALUES
    -- Refus
    ('vendeur : son rôle', 'authenticated', v, 'ok:0', format('UPDATE public.profiles SET role_slug=''super_admin'' WHERE id=%L', v)),
    ('vendeur : son organisation', 'authenticated', v, 'ok:0', format('UPDATE public.profiles SET organization_id=%L WHERE id=%L', b, v)),
    ('vendeur : salaire, import, actif', 'authenticated', v, 'ok:0', format('UPDATE public.profiles SET base_salary=9, can_import_history=true, is_active=true WHERE id=%L', v)),
    ('vendeur : un collègue', 'authenticated', v, 'ok:0', format('UPDATE public.profiles SET full_name=''Z'' WHERE id=%L', g)),
    ('vendeur : crée un profil', 'authenticated', v, '42501', format('INSERT INTO public.profiles(id,organization_id,full_name,role_slug) VALUES (gen_random_uuid(),%L,''Z'',''vendeur'')', a)),
    ('gérant : devient super_admin', 'authenticated', g, '42501', format('UPDATE public.profiles SET role_slug=''super_admin'' WHERE id=%L', g)),
    ('gérant : change son organisation', 'authenticated', g, '42501', format('UPDATE public.profiles SET organization_id=%L WHERE id=%L', b, g)),
    ('gérant : retire son organisation', 'authenticated', g, '42501', format('UPDATE public.profiles SET organization_id=NULL WHERE id=%L', g)),
    ('gérant : employé super_admin', 'authenticated', g, '42501', format('UPDATE public.profiles SET role_slug=''super_admin'' WHERE id=%L', v)),
    ('gérant : employé vers une autre org', 'authenticated', g, '42501', format('UPDATE public.profiles SET organization_id=%L WHERE id=%L', b, v)),
    ('gérant : employé d''une autre org', 'authenticated', g, 'ok:0', format('UPDATE public.profiles SET full_name=''Z'' WHERE id=%L', e)),
    ('gérant : PIN d''un super_admin de son org', 'authenticated', g, 'ok:0', format('UPDATE public.profiles SET pin_code=''Z'' WHERE id=%L', sa2)),
    ('gérant : supprime un super_admin', 'authenticated', g, 'ok:0', format('DELETE FROM public.profiles WHERE id=%L', sa2)),
    ('gérant : se supprime', 'authenticated', g, 'ok:0', format('DELETE FROM public.profiles WHERE id=%L', g)),
    ('gérant : crée dans une autre org', 'authenticated', g, '42501', format('INSERT INTO public.profiles(id,organization_id,full_name,role_slug) VALUES (gen_random_uuid(),%L,''Z'',''vendeur'')', b)),
    ('gérant : crée un super_admin', 'authenticated', g, '42501', format('INSERT INTO public.profiles(id,organization_id,full_name,role_slug) VALUES (gen_random_uuid(),%L,''Z'',''super_admin'')', a)),
    ('gérant suspendu : se réactive', 'authenticated', gs, 'ok:0', format('UPDATE public.profiles SET is_active=true WHERE id=%L', gs)),
    ('gérant suspendu : modifie un employé', 'authenticated', gs, 'ok:0', format('UPDATE public.profiles SET base_salary=9 WHERE id=%L', v)),
    ('inscrit : rejoint une organisation', 'authenticated', x, 'ok:0', format('UPDATE public.profiles SET organization_id=%L WHERE id=%L', a, x)),
    ('anon : modifie', 'anon', NULL, '42501', format('UPDATE public.profiles SET full_name=''Z'' WHERE id=%L', v)),
    -- Écran Équipe
    ('Équipe : fiche employé complète', 'authenticated', g, 'ok:1', format('UPDATE public.profiles SET full_name=''N'', role_slug=''patissier'', theme_color=''#111'', auto_lock_seconds=30, phone=''1'', hire_date=''2026-01-01'', contract_type=''part_time'', base_salary=5, avatar_url=''u'', can_import_history=true, pin_code=''h'' WHERE id=%L AND organization_id=%L', v, a)),
    ('Équipe : nommer un gérant', 'authenticated', g, 'ok:1', format('UPDATE public.profiles SET role_slug=''gerant'' WHERE id=%L AND organization_id=%L', v, a)),
    ('Équipe : désactiver', 'authenticated', g, 'ok:1', format('UPDATE public.profiles SET is_active=false WHERE id=%L AND organization_id=%L', v, a)),
    ('Équipe : réactiver', 'authenticated', g, 'ok:1', format('UPDATE public.profiles SET is_active=true WHERE id=%L AND organization_id=%L', gs, a)),
    ('Équipe : sa propre fiche', 'authenticated', g, 'ok:1', format('UPDATE public.profiles SET role_slug=''gerant'', base_salary=7, phone=''2'' WHERE id=%L AND organization_id=%L', g, a)),
    ('Équipe : un autre gérant', 'authenticated', g, 'ok:1', format('UPDATE public.profiles SET phone=''2'' WHERE id=%L', g2)),
    ('Équipe : création (service_role)', 'service_role', NULL, 'ok:1', format('INSERT INTO public.profiles(id,organization_id,full_name,role_slug,is_active) VALUES (%L,%L,''N'',''gerant'',true) ON CONFLICT (id) DO UPDATE SET organization_id=EXCLUDED.organization_id, role_slug=EXCLUDED.role_slug', x, a)),
    ('gérant : supprime un employé', 'authenticated', g, 'ok:1', format('DELETE FROM public.profiles WHERE id=%L', v)),
    -- Écran Admin
    ('Admin : rôle et état', 'authenticated', sa, 'ok:1', format('UPDATE public.profiles SET role_slug=''super_admin'', is_active=true WHERE id=%L', v)),
    ('Admin : nouveau gérant (upsert)', 'authenticated', sa, 'ok:1', format('INSERT INTO public.profiles(id,full_name,role_slug,organization_id,pin_code,is_active,auto_lock_seconds) VALUES (%L,''N'',''gerant'',%L,''h'',true,120) ON CONFLICT (id) DO UPDATE SET full_name=EXCLUDED.full_name, role_slug=EXCLUDED.role_slug, organization_id=EXCLUDED.organization_id, pin_code=EXCLUDED.pin_code', x, a)),
    ('Admin : suspendre l''organisation', 'authenticated', sa, 'ok:5', format('UPDATE public.profiles SET is_active=false WHERE organization_id=%L', a)),
    ('Admin : réactiver l''organisation', 'authenticated', sa, 'ok:5', format('UPDATE public.profiles SET is_active=true WHERE organization_id=%L', a)),
    ('Admin : PIN', 'authenticated', sa, 'ok:1', format('UPDATE public.profiles SET pin_code=''h'' WHERE id=%L', v)),
    ('Admin : supprimer les profils d''une org', 'authenticated', sa, 'ok:5', format('DELETE FROM public.profiles WHERE organization_id=%L', a))
  ) t(l, ro, uid, att, q) LOOP
    BEGIN
      PERFORM set_config('request.jwt.claim.sub', COALESCE(r.uid::text, ''), true),
              set_config('request.jwt.claims', jsonb_strip_nulls(jsonb_build_object('sub', r.uid, 'role', r.ro))::text, true);
      EXECUTE format('SET LOCAL ROLE %I', r.ro);
      EXECUTE r.q; GET DIAGNOSTICS n = ROW_COUNT; obtenu := 'ok:' || n;
      RAISE EXCEPTION USING ERRCODE = 'P9999', MESSAGE = 'annule';
    EXCEPTION WHEN SQLSTATE 'P9999' THEN NULL; WHEN OTHERS THEN obtenu := SQLSTATE;
    END;
    RESET ROLE;
    essai := r.l; attendu := r.att; RETURN NEXT;
  END LOOP;
END $t$;

DO $$
DECLARE v_ecarts TEXT;
BEGIN
  SELECT string_agg(essai || ' (attendu ' || attendu || ', obtenu ' || obtenu || ')', '; ') INTO v_ecarts
  FROM pg_temp.essais() WHERE attendu IS DISTINCT FROM obtenu;
  IF v_ecarts IS NOT NULL THEN RAISE EXCEPTION 'ECHEC : %', v_ecarts; END IF;
END $$;
SELECT 'TOUS LES TESTS OK' AS resultat;
