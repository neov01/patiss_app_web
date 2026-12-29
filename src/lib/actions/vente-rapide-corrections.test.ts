import { beforeEach, describe, expect, it, vi } from 'vitest'
import { callsTo, createSupabaseFake, hasOp } from '@/test/supabase-fake'

const { rpc, requireRoleContext, requireOpenSalesSession } = vi.hoisted(() => ({
  rpc: vi.fn(),
  requireRoleContext: vi.fn(),
  requireOpenSalesSession: vi.fn(),
}))

vi.mock('next/cache', () => ({ revalidatePath: vi.fn() }))
vi.mock('@/lib/utils/subscription', () => ({ ensureActiveSubscription: vi.fn().mockResolvedValue({ active: true }) }))
vi.mock('@/lib/auth/organization-context', () => ({
  AuthContextError: class AuthContextError extends Error {},
  requireRoleContext,
  requireOpenSalesSession,
}))

import { corrigerVenteRapide, getVenteRapideCorrections } from './vente-rapide-corrections'

const SALE_ID = '33333333-3333-4333-8333-333333333333'
const ITEM_ID = '44444444-4444-4444-8444-444444444444'
const PRODUCT_ID = '55555555-5555-4555-8555-555555555555'
const TOKEN = '2026-12-29T18:40:00.123456+00:00'

const input = (patch: Record<string, unknown> = {}) => ({
  transactionId: SALE_ID,
  expectedCorrectedAt: TOKEN,
  paymentMethod: 'Wave',
  paymentDetails: { Wave: 12000 },
  items: [{ item_id: ITEM_ID, quantity: 1 }, { product_id: PRODUCT_ID, quantity: 2 }],
  reason: '  Payé par Wave  ',
  ...patch,
})

describe('corrigerVenteRapide', () => {
  beforeEach(() => {
    rpc.mockReset().mockResolvedValue({ data: TOKEN, error: null })
    requireOpenSalesSession.mockReset().mockResolvedValue('session-1')
    requireRoleContext.mockReset().mockResolvedValue({ supabase: { rpc }, userId: 'employe-1', organizationId: 'org-1', role: 'vendeur' })
  })

  it('transmet la saisie et l’employé vérifié par le serveur, sans prix ni organisation', async () => {
    expect(await corrigerVenteRapide(input())).toEqual({ success: true })
    expect(rpc).toHaveBeenCalledWith('corriger_vente_rapide_atomic', {
      p_transaction_id: SALE_ID,
      p_expected_corrected_at: TOKEN,
      p_payment_details: { Wave: 12000 },
      p_payment_method: 'Wave',
      p_items: [{ item_id: ITEM_ID, quantity: 1 }, { product_id: PRODUCT_ID, quantity: 2 }],
      p_reason: 'Payé par Wave',
      p_actor_id: 'employe-1',
    })
    expect(requireRoleContext).toHaveBeenCalledWith(['vendeur', 'gerant', 'super_admin'])
  })

  it.each([
    ['un prix envoyé', { items: [{ product_id: PRODUCT_ID, quantity: 1, unit_price: 1 }] }],
    ['une quantité décimale', { items: [{ item_id: ITEM_ID, quantity: 1.5 }] }],
    ['aucune ligne', { items: [] }],
    ['un moyen inconnu', { paymentDetails: { Chèque: 12000 } }],
    ['un montant négatif', { paymentDetails: { Wave: -1 } }],
    ['un motif trop court', { reason: ' x ' }],
  ])('refuse %s sans appeler la base', async (_label, patch) => {
    expect(await corrigerVenteRapide(input(patch))).toHaveProperty('error')
    expect(rpc).not.toHaveBeenCalled()
  })

  it('affiche les messages métier', async () => {
    rpc.mockResolvedValue({ data: null, error: { code: 'PC003', message: 'Stock insuffisant pour Cake B (disponible : 2).' } })
    expect(await corrigerVenteRapide(input())).toEqual({ error: 'Stock insuffisant pour Cake B (disponible : 2).' })
  })

  it('explique le refus quand la vente a déjà été remboursée au-delà du nouveau total', async () => {
    const message = 'Cette vente a déjà été remboursée de 4000. Son montant ne peut pas descendre en dessous.'
    rpc.mockResolvedValue({ data: null, error: { code: 'PR009', message } })
    expect(await corrigerVenteRapide(input())).toEqual({ error: message })
  })

  it('masque les erreurs techniques', async () => {
    vi.spyOn(console, 'error').mockImplementationOnce(() => {})
    rpc.mockResolvedValue({ data: null, error: { code: '40P01', message: 'deadlock detected' } })
    expect(await corrigerVenteRapide(input())).toEqual({ error: "La correction n'a pas été enregistrée. Réessayez." })
  })
})

describe('getVenteRapideCorrections', () => {
  it("lit une page de l'organisation, pour le gérant", async () => {
    const fake = createSupabaseFake({
      vente_rapide_corrections: () => ({ data: [{ id: 'c1' }], error: null, count: 31 }),
    })
    requireRoleContext.mockReset().mockResolvedValue({ supabase: fake.client, organizationId: 'org-1', role: 'gerant' })

    expect(await getVenteRapideCorrections({ page: 1, pageSize: 30 })).toEqual({ entries: [{ id: 'c1' }], count: 31, hasMore: true })
    expect(requireRoleContext).toHaveBeenCalledWith(['gerant', 'super_admin'])
    const [call] = callsTo(fake.calls, 'vente_rapide_corrections')
    expect(hasOp(call, 'eq', ['organization_id', 'org-1'])).toBe(true)
    expect(hasOp(call, 'range', [0, 29])).toBe(true)
  })
})
