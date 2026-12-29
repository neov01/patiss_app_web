import bcrypt from 'bcryptjs'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createSupabaseFake, opArg, type FakeCall } from '@/test/supabase-fake'

const { jar, state, requireOrgRole } = vi.hoisted(() => ({
  jar: new Map<string, string>(),
  state: { client: null as unknown },
  requireOrgRole: vi.fn(),
}))

vi.mock('server-only', () => ({}))
vi.mock('next/headers', () => ({
  cookies: async () => ({
    get: (name: string) => (jar.has(name) ? { name, value: jar.get(name) } : undefined),
    set: (name: string, value: string, options?: { maxAge?: number }) => {
      if (options?.maxAge === 0) jar.delete(name)
      else jar.set(name, value)
    },
  }),
}))
vi.mock('@supabase/supabase-js', () => ({ createClient: () => state.client }))
vi.mock('@/lib/auth/organization-context', () => ({ requireOrgRole }))

import { getKioskProfiles, loginWithPin, logoutKiosk, openKioskForMyShop, verifyKioskCode } from './auth'
import { createKioskToken, verifyKioskToken } from '@/lib/kiosk-token'

const row = (patch: Record<string, unknown>): Record<string, unknown> => ({
  organization_id: 'org-1',
  avatar_url: null,
  auto_lock_seconds: 60,
  is_active: true,
  created_at: '2026-01-01',
  theme_color: '#fff',
  phone: '0700000000',
  hire_date: '2026-01-01',
  contract_type: 'full_time',
  base_salary: 150000,
  can_import_history: false,
  pin_code: bcrypt.hashSync('7421', 4),
  ...patch,
})

const PROFILES = [
  row({ id: 'vendeur-1', full_name: 'Awa', role_slug: 'vendeur' }),
  row({ id: 'gerant-1', full_name: 'Binta', role_slug: 'gerant' }),
  row({ id: 'inactif-1', full_name: 'Chloé', role_slug: 'vendeur', is_active: false }),
  row({ id: 'vendeur-2', full_name: 'Dany', role_slug: 'vendeur', organization_id: 'org-2' }),
]
const ORGS = [
  { id: 'org-1', name: 'Boutique 1', kiosk_code: 'BOUT1111' },
  { id: 'org-2', name: 'Boutique 2', kiosk_code: 'BOUT2222' },
]

// Rend les seules colonnes demandées et applique les filtres, comme PostgREST.
function table(rows: Record<string, unknown>[]) {
  return (call: FakeCall) => {
    const columns = String(call.ops.find(([op]) => op === 'select')?.[1][0] ?? '*')
    const found = rows
      .filter(r => call.ops.every(([op, args]) => {
        if (op === 'eq') return r[args[0] as string] === args[1]
        if (op === 'in') return (args[1] as unknown[]).includes(r[args[0] as string])
        return true
      }))
      .map(r => columns === '*' ? r : Object.fromEntries(columns.split(',').map(c => [c.trim(), r[c.trim()]])))
    const single = call.ops.some(([op]) => op === 'single')
    if (!single) return { data: found, error: null }
    return found.length === 1 ? { data: found[0], error: null } : { data: null, error: { message: 'introuvable' } }
  }
}

let calls: FakeCall[]

beforeEach(() => {
  vi.stubEnv('CRON_SECRET', 'secret-de-test-suffisamment-long')
  vi.spyOn(console, 'error').mockImplementation(() => {})
  jar.clear()
  requireOrgRole.mockReset()
  const fake = createSupabaseFake({ profiles: table(PROFILES), organizations: table(ORGS) })
  state.client = fake.client
  calls = fake.calls
})
afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllEnvs()
})

describe('getKioskProfiles', () => {
  it('ne renvoie que les colonnes affichées par l’écran', async () => {
    await verifyKioskCode('bout1111')
    expect(await getKioskProfiles('org-1')).toEqual({
      success: true,
      profiles: [{ id: 'vendeur-1', full_name: 'Awa', role_slug: 'vendeur', avatar_url: null }],
    })
  })

  it('redemande le code et ne lit rien sans preuve de boutique', async () => {
    expect(await getKioskProfiles('org-1')).toMatchObject({ needsShopCode: true })
    expect(calls).toHaveLength(0)
  })

  it('refuse une autre boutique que celle du code saisi', async () => {
    await verifyKioskCode('BOUT1111')
    calls.length = 0
    expect(await getKioskProfiles('org-2')).toMatchObject({ needsShopCode: true })
    expect(calls).toHaveLength(0)
  })

  it('n’ouvre rien après un mauvais code', async () => {
    expect(await verifyKioskCode('FAUX0000')).toHaveProperty('error')
    expect(await getKioskProfiles('org-1')).toMatchObject({ needsShopCode: true })
  })
})

describe('loginWithPin', () => {
  it('ouvre la session sans renvoyer le profil', async () => {
    await verifyKioskCode('BOUT1111')
    expect(await loginWithPin('vendeur-1', '7421')).toEqual({ success: true })
    expect(verifyKioskToken(jar.get('kiosk_token')!)).toMatchObject({ userId: 'vendeur-1', orgId: 'org-1' })
  })

  it.each([
    ['un mauvais PIN', 'vendeur-1', '0000'],
    ['un gérant, même avec le bon PIN', 'gerant-1', '7421'],
    ['un employé d’une autre boutique', 'vendeur-2', '7421'],
    ['un employé inactif', 'inactif-1', '7421'],
  ])('refuse %s', async (_cas, id, pin) => {
    await verifyKioskCode('BOUT1111')
    const res = await loginWithPin(id, pin)
    expect(Object.keys(res)).toEqual(['error'])
    expect(jar.has('kiosk_token')).toBe(false)
  })

  it('refuse sans preuve de boutique et ne lit aucun profil', async () => {
    expect(await loginWithPin('vendeur-1', '7421')).toMatchObject({ needsShopCode: true })
    expect(calls).toHaveLength(0)
    expect(jar.has('kiosk_token')).toBe(false)
  })
})

describe('retour à l’écran du kiosque', () => {
  it('garde la boutique après la déconnexion de l’employé', async () => {
    jar.set('kiosk_token', createKioskToken('vendeur-1', 'org-1'))
    await logoutKiosk()
    expect(jar.has('kiosk_token')).toBe(false)
    expect(await getKioskProfiles('org-1')).toMatchObject({ success: true })
  })

  it('n’ouvre aucune boutique avec une session falsifiée', async () => {
    jar.set('kiosk_token', `${createKioskToken('vendeur-1', 'org-1')}x`)
    await logoutKiosk()
    expect(await getKioskProfiles('org-1')).toMatchObject({ needsShopCode: true })
  })

  it('ouvre au gérant sa propre boutique', async () => {
    requireOrgRole.mockResolvedValue({ organizationId: 'org-1' })
    expect(await openKioskForMyShop()).toEqual({ success: true })
    expect(requireOrgRole).toHaveBeenCalledWith(['gerant', 'super_admin'])
    const res = await getKioskProfiles('org-1')
    expect(res).toMatchObject({ success: true })
    expect(opArg(calls[0], 'eq', 'organization_id')).toBe('org-1')
  })

  it('refuse à qui n’est pas gérant', async () => {
    requireOrgRole.mockRejectedValue(new Error('Accès refusé'))
    expect(await openKioskForMyShop()).toEqual({ error: 'Accès refusé' })
    expect(await getKioskProfiles('org-1')).toMatchObject({ needsShopCode: true })
  })
})
