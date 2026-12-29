import type { Profile } from '@/types/supabase'

type BaseField = 'id' | 'organization_id' | 'full_name' | 'role_slug' | 'avatar_url' | 'theme_color' | 'auto_lock_seconds'
type RecordField = 'phone' | 'hire_date' | 'contract_type' | 'base_salary' | 'can_import_history'

export type SidebarProfile = Pick<Profile, BaseField> & Partial<Pick<Profile, RecordField>>

export type SidebarProfileSource = Pick<Profile, BaseField | RecordField>

/** Seuls ces rôles peuvent enregistrer une fiche employé (voir updateEmployee). */
export function canEditOwnRecord(roleSlug: string): boolean {
  return roleSlug === 'gerant' || roleSlug === 'super_admin'
}

/** Champs du profil transmis au navigateur par la barre latérale. */
export function toSidebarProfile(profile: SidebarProfileSource): SidebarProfile {
  const base: SidebarProfile = {
    id: profile.id,
    organization_id: profile.organization_id,
    full_name: profile.full_name,
    role_slug: profile.role_slug,
    avatar_url: profile.avatar_url,
    theme_color: profile.theme_color,
    auto_lock_seconds: profile.auto_lock_seconds,
  }
  if (!canEditOwnRecord(profile.role_slug)) return base
  return {
    ...base,
    phone: profile.phone,
    hire_date: profile.hire_date,
    contract_type: profile.contract_type,
    base_salary: profile.base_salary,
    can_import_history: profile.can_import_history,
  }
}
