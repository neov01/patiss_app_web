import { beforeEach, describe, expect, it, vi } from 'vitest'

const { rpc, requireRoleContext } = vi.hoisted(() => ({ rpc: vi.fn(), requireRoleContext: vi.fn() }))

vi.mock('next/cache', () => ({ revalidatePath: vi.fn() }))
vi.mock('@/lib/auth/organization-context', () => ({
    AuthContextError: class AuthContextError extends Error {},
    requireRoleContext,
    requireOpenSalesSession: vi.fn().mockResolvedValue('session-1'),
}))

import { createSupabaseFake, hasOp, type FakeHandler } from '@/test/supabase-fake'
import { getRefundableSales, rembourserTransaction } from './caisse'

const REFUND_ID = '11111111-1111-4111-8111-111111111111'
const SALE_ID = '22222222-2222-4222-8222-222222222222'
const payload = { refundId: REFUND_ID, originalTransactionId: SALE_ID, amount: 4000, reason: '  Produit abîmé ', paymentMethod: 'Wave' as const }

beforeEach(() => {
    rpc.mockReset()
    requireRoleContext.mockReset().mockResolvedValue({ supabase: { rpc }, userId: 'u', organizationId: 'org-1', role: 'gerant' })
    vi.spyOn(console, 'error').mockImplementation(() => {})
})

describe('rembourserTransaction', () => {
    it('passe uniquement par la RPC, avec le même identifiant à chaque envoi', async () => {
        rpc.mockResolvedValue({ data: REFUND_ID, error: null })
        expect(await rembourserTransaction(payload)).toEqual({ success: true })
        expect(rpc).toHaveBeenCalledWith('rembourser_transaction_atomic', {
            p_refund_id: REFUND_ID,
            p_transaction_id: SALE_ID,
            p_amount: 4000,
            p_payment_method: 'Wave',
            p_reason: 'Produit abîmé',
            // Session kiosque : auth.uid() est NULL en base, l'acteur vient du serveur.
            p_actor_id: 'u',
        })
        expect(requireRoleContext).toHaveBeenCalledWith(['gerant', 'super_admin'])
    })

    it.each([{ amount: -1 }, { amount: 0 }, { amount: NaN }, { reason: ' a ' }])('refuse %o sans appeler la base', async overrides => {
        expect(await rembourserTransaction({ ...payload, ...overrides })).toHaveProperty('error')
        expect(rpc).not.toHaveBeenCalled()
    })

    it('transmet le refus de la base quand le plafond est dépassé', async () => {
        rpc.mockResolvedValue({ data: null, error: { code: 'PR008', message: 'Le remboursement dépasse le montant restant (3000).' } })
        expect(await rembourserTransaction(payload)).toEqual({ error: 'Le remboursement dépasse le montant restant (3000).' })
    })
})

describe('getRefundableSales', () => {
    const useFake = (transactions: FakeHandler, orders: FakeHandler = () => ({ data: [], error: null })) => {
        const fake = createSupabaseFake({ transactions, orders })
        requireRoleContext.mockResolvedValue({ supabase: fake.client, userId: 'u', organizationId: 'org-1', role: 'gerant' })
        return fake
    }
    const sale = { id: SALE_ID, created_at: null, client_name: 'Awa', reference_code: 'REF', amount: 10000, payment_method: 'wave', payment_details: {}, order_id: null, orders: null }

    it('reste dans la pâtisserie et déduit les remboursements précédents', async () => {
        const { calls } = useFake(call => call.ops.some(([op, args]) => op === 'in' && args[0] === 'refund_of_transaction_id')
            ? { data: [{ refund_of_transaction_id: SALE_ID, amount: -2500 }], error: null }
            : { data: [sale], error: null })
        const result = await getRefundableSales()
        expect(result).toMatchObject({ sales: [{ id: SALE_ID, remaining: 7500, defaultMethod: 'Wave' }] })
        expect(calls.every(call => hasOp(call, 'eq', ['organization_id', 'org-1']))).toBe(true)
    })

    it("signale une erreur plutôt que d'afficher un reste faux", async () => {
        useFake(call => call.ops.some(([op, args]) => op === 'in' && args[0] === 'refund_of_transaction_id')
            ? { data: null, error: { message: 'timeout' } }
            : { data: [sale], error: null })
        expect(await getRefundableSales()).toHaveProperty('error')
    })
})
