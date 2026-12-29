import { describe, expect, it } from 'vitest'
import { defaultRefundMethod, refundErrorMessage, toRefundableSales, type RefundCandidateRow } from './refunds'

const row = (overrides: Partial<RefundCandidateRow> = {}): RefundCandidateRow => ({
  id: 'tx-1',
  created_at: '2026-12-29T10:00:00Z',
  client_name: 'Vente vitrine',
  reference_code: 'ABCD1234',
  amount: 10000,
  payment_method: 'cash',
  payment_details: { 'Espèces': 10000 },
  order_id: null,
  orders: null,
  ...overrides,
})

describe('toRefundableSales', () => {
  it('déduit les remboursements déjà faits et masque les ventes soldées', () => {
    const sales = toRefundableSales(
      [row(), row({ id: 'tx-2', amount: 4000 })],
      [
        { refund_of_transaction_id: 'tx-1', amount: -3000 },
        { refund_of_transaction_id: 'tx-1', amount: -2000 },
        { refund_of_transaction_id: 'tx-2', amount: -4000 },
      ]
    )
    expect(sales).toHaveLength(1)
    expect(sales[0]).toMatchObject({ id: 'tx-1', amount: 10000, refunded: 5000, remaining: 5000 })
  })

  it('écarte les commandes en cours ou supprimées, garde les livrées et annulées', () => {
    const order = (id: string, status: string, deleted_at: string | null = null) =>
      row({ id, order_id: `o-${id}`, orders: { order_number: `CMD-${id}`, status, deleted_at } })
    const sales = toRefundableSales(
      [order('a', 'confirmed'), order('b', 'delivered'), order('c', 'cancelled'), order('d', 'completed'), order('e', 'delivered', '2026-12-01')],
      []
    )
    expect(sales.map(s => s.id)).toEqual(['b', 'c', 'd'])
    expect(sales[0].reference).toBe('CMD-b')
  })
})

describe('defaultRefundMethod', () => {
  it("reprend le moyen d'origine, MTN compris", () => {
    expect(defaultRefundMethod('wave', { wave: 5000 })).toBe('Wave')
    expect(defaultRefundMethod('mobile_money', { mobile_money: 5000 })).toBe('MTN MOMO')
    expect(defaultRefundMethod('orange_money', null)).toBe('Orange Money')
  })
  it('prend la plus grosse part d’un paiement mixte, stocké « cash »', () => {
    expect(defaultRefundMethod('cash', { 'Espèces': 1000, Wave: 4000 })).toBe('Wave')
  })
})

describe('refundErrorMessage', () => {
  it('transmet les refus métier et masque les erreurs techniques', () => {
    expect(refundErrorMessage({ code: 'PR008', message: 'Le remboursement dépasse le montant restant (3000).' }))
      .toBe('Le remboursement dépasse le montant restant (3000).')
    expect(refundErrorMessage({ code: '42P01', message: 'relation inconnue' })).toBe("Le remboursement n'a pas été enregistré. Réessayez.")
  })
})
