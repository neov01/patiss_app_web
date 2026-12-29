import { describe, expect, it } from 'vitest'
import {
  canCorrectVenteRapide,
  describeCorrection,
  isMixedPayment,
  isValidCorrectionReason,
  primaryPaymentMethod,
  readSalePayment,
  type VenteRapideSnapshot,
} from './vente-rapide-correction'

const sale = {
  created_at: '2026-12-29T18:25:59.228281+00:00',
  order_id: null,
  label_type: 'VENTE_DIRECTE',
  is_historical: false,
}
const context = { roleSlug: 'vendeur', sessionOpenedAt: '2026-12-29T15:49:12+00:00', isConsultationMode: false }

const snapshot = (patch: Partial<VenteRapideSnapshot> = {}): VenteRapideSnapshot => ({
  amount: 10000,
  payment_method: 'cash',
  payment_details: { Espèces: 10000 },
  items: [{ item_id: 'i1', product_id: 'p1', name: 'Cake A', quantity: 1, unit_price: 10000 }],
  ...patch,
})
// toLocaleString('fr-FR') utilise des espaces insécables.
const plain = (value: unknown) => JSON.parse(JSON.stringify(value).replace(/[\u00a0\u202f]/g, ' '))

describe('canCorrectVenteRapide', () => {
  it('accepte vendeur, gérant et super_admin pendant la session', () => {
    for (const roleSlug of ['vendeur', 'gerant', 'super_admin']) {
      expect(canCorrectVenteRapide(sale, { ...context, roleSlug })).toBe(true)
    }
  })

  it('refuse hors session, en consultation ou pour un autre rôle', () => {
    expect(canCorrectVenteRapide(sale, { ...context, sessionOpenedAt: null })).toBe(false)
    expect(canCorrectVenteRapide(sale, { ...context, sessionOpenedAt: '2026-12-29T19:00:00+00:00' })).toBe(false)
    expect(canCorrectVenteRapide(sale, { ...context, isConsultationMode: true })).toBe(false)
    expect(canCorrectVenteRapide(sale, { ...context, roleSlug: 'patissier' })).toBe(false)
  })

  it('refuse une vente historique, liée ou sans date', () => {
    expect(canCorrectVenteRapide({ ...sale, is_historical: true }, context)).toBe(false)
    expect(canCorrectVenteRapide({ ...sale, order_id: 'o1' }, context)).toBe(false)
    expect(canCorrectVenteRapide({ ...sale, created_at: null }, context)).toBe(false)
  })
})

describe('paiement', () => {
  it('fait confiance à la répartition plutôt qu’à payment_method', () => {
    const mixed = { amount: 10000, payment_method: 'cash', payment_details: { Wave: 4000, Espèces: 6000 } }
    expect(readSalePayment(mixed)).toMatchObject({ Wave: 4000, Espèces: 6000 })
    expect(isMixedPayment(mixed)).toBe(true)
  })

  it('retombe sur payment_method sans répartition, avec les codes de la base', () => {
    const mtn = { amount: 5000, payment_method: 'mobile_money', payment_details: null }
    expect(readSalePayment(mtn)['MTN MOMO']).toBe(5000)
    expect(primaryPaymentMethod(mtn)).toBe('MTN MOMO')
    expect(isMixedPayment(mtn)).toBe(false)
  })

  it('accepte aussi un libellé comme payment_method', () => {
    expect(primaryPaymentMethod({ amount: 0, payment_method: 'Wave', payment_details: {} })).toBe('Wave')
  })
})

describe('isValidCorrectionReason', () => {
  it('exige 3 à 500 caractères utiles', () => {
    expect(isValidCorrectionReason('  ab ')).toBe(false)
    expect(isValidCorrectionReason('abc')).toBe(true)
    expect(isValidCorrectionReason('a'.repeat(501))).toBe(false)
  })
})

describe('describeCorrection', () => {
  it('ne renvoie rien sans changement', () => {
    expect(describeCorrection(snapshot(), snapshot(), 'FCFA')).toEqual([])
  })

  it('décrit un changement de moyen de paiement', () => {
    const after = snapshot({ payment_method: 'wave', payment_details: { Wave: 10000 } })
    expect(describeCorrection(snapshot(), after, 'FCFA')).toEqual([{ label: 'Paiement', before: 'Espèces', after: 'Wave' }])
  })

  it('décrit produits, total et paiement mixte', () => {
    const after = snapshot({
      amount: 12000,
      payment_details: { Wave: 2000, Espèces: 10000 },
      items: [{ item_id: null, product_id: 'p2', name: 'Cake B', quantity: 1, unit_price: 12000 }],
    })
    expect(plain(describeCorrection(snapshot(), after, 'FCFA'))).toEqual([
      { label: 'Produits', before: '1 × Cake A', after: '1 × Cake B' },
      { label: 'Total', before: '10 000 FCFA', after: '12 000 FCFA' },
      { label: 'Paiement', before: 'Espèces', after: 'Espèces 10 000 FCFA + Wave 2 000 FCFA' },
    ])
  })
})
