import { describe, expect, it } from 'vitest'
import { toSidebarProfile } from './sidebar-profile'

const row = {
  id: 'p-1',
  organization_id: 'org-1',
  full_name: 'Awa',
  role_slug: 'vendeur',
  avatar_url: null,
  theme_color: '#fff',
  auto_lock_seconds: 60,
  phone: '0700000000',
  hire_date: '2026-01-01',
  contract_type: 'full_time',
  base_salary: 150000,
  can_import_history: true,
  is_active: true,
  pin_code: 'hachage',
  organizations: { name: 'Boutique 1', kiosk_code: 'BOUT1111' },
}

const BASE = ['auto_lock_seconds', 'avatar_url', 'full_name', 'id', 'organization_id', 'role_slug', 'theme_color']

describe('toSidebarProfile', () => {
  it.each(['vendeur', 'patissier'])('ne transmet aucune donnée RH pour un %s', role_slug => {
    expect(Object.keys(toSidebarProfile({ ...row, role_slug })).sort()).toEqual(BASE)
  })

  it.each(['gerant', 'super_admin'])('ajoute la fiche modifiable pour un %s, jamais le PIN', role_slug => {
    expect(Object.keys(toSidebarProfile({ ...row, role_slug })).sort()).toEqual(
      [...BASE, 'base_salary', 'can_import_history', 'contract_type', 'hire_date', 'phone'].sort()
    )
  })
})
