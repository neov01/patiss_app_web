import { describe, expect, it } from 'vitest'
import { calculateCaisseMetrics } from './caisse-metrics'

describe('caisse metrics domain helpers', () => {
  it('aggregates transaction labels, payment methods, and pending balances', () => {
    const metrics = calculateCaisseMetrics(
      [
        { amount: 5000, payment_method: 'Espèces', payment_details: null, label_type: 'ACOMPTE' },
        { amount: 3000, payment_method: 'MIXTE', payment_details: { Wave: 2000, especes: 1000 }, label_type: 'SOLDE' },
        { amount: 4000, payment_method: 'Orange Money', payment_details: null, label_type: 'VENTE_DIRECTE' },
      ],
      [
        { total_amount: 10000, deposit_amount: 5000, status: 'pending' },
        { total_amount: 8000, deposit_amount: 8000, status: 'completed' },
        { total_amount: 7000, deposit_amount: 0, status: 'cancelled' },
      ]
    )

    expect(metrics.totalAcomptes).toBe(5000)
    expect(metrics.totalSoldes).toBe(3000)
    expect(metrics.totalVentesDirectes).toBe(4000)
    expect(metrics.paymentBreakdown['Espèces']).toBe(6000)
    expect(metrics.paymentBreakdown.Wave).toBe(2000)
    expect(metrics.paymentBreakdown['Orange Money']).toBe(4000)
    expect(metrics.totalPending).toBe(5000)
    expect(metrics.completedOrders).toBe(1)
  })

  describe('remboursements', () => {
    const vente = { amount: 10000, payment_method: 'cash', payment_details: { 'Espèces': 10000 }, label_type: 'VENTE_DIRECTE' }
    const remboursement = (payment_method: string, payment_details: Record<string, number>) => ({
      amount: Object.values(payment_details).reduce((sum, v) => sum + v, 0),
      payment_method,
      payment_details,
      label_type: 'REMBOURSEMENT',
    })

    it('diminue le total et le moyen de paiement rendu', () => {
      const metrics = calculateCaisseMetrics([vente, remboursement('cash', { 'Espèces': -4000 })], [])
      expect(metrics.totalRevenue).toBe(6000)
      expect(metrics.paymentBreakdown['Espèces']).toBe(6000)
      expect(metrics.totalVentesDirectes).toBe(10000)
      expect(metrics.totalRemboursements).toBe(4000)
    })

    it('retire MTN de MTN, pas d’Orange Money', () => {
      const metrics = calculateCaisseMetrics([vente, remboursement('mobile_money', { 'MTN MOMO': -4000 })], [])
      expect(metrics.paymentBreakdown['MTN MOMO']).toBe(-4000)
      expect(metrics.paymentBreakdown['Orange Money']).toBe(0)
      expect(metrics.totalRevenue).toBe(6000)
    })

    it('respecte la ventilation d’un montant négatif mixte', () => {
      const metrics = calculateCaisseMetrics([vente, remboursement('cash', { 'Espèces': -1000, Wave: -3000 })], [])
      expect(metrics.paymentBreakdown['Espèces']).toBe(9000)
      expect(metrics.paymentBreakdown.Wave).toBe(-3000)
    })

    it('ventes, acomptes et soldes moins remboursements égalent le total', () => {
      const m = calculateCaisseMetrics([vente, remboursement('wave', { Wave: -2500 })], [])
      expect(m.totalVentesDirectes + m.totalAcomptes + m.totalSoldes - m.totalRemboursements).toBe(m.totalRevenue)
    })
  })
})
