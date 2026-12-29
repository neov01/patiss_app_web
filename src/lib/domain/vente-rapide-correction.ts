import {
  emptyPaymentBreakdown,
  normalizePaymentDetails,
  PAYMENT_METHODS,
  paymentBreakdownTotal,
  type CanonicalPaymentMethod,
  type PaymentBreakdown,
  type PaymentDetails,
} from './payments'

export const CORRECTION_REASON_MIN = 3
export const CORRECTION_REASON_MAX = 500

const CORRECTION_ROLES = ['vendeur', 'gerant', 'super_admin']

/** Codes écrits par normalize_payment_method() en base. */
const DB_METHODS: Record<string, CanonicalPaymentMethod> = {
  cash: 'Espèces',
  orange_money: 'Orange Money',
  wave: 'Wave',
  mobile_money: 'MTN MOMO',
  moov_money: 'Moov Money',
}

export type VenteRapideSnapshotItem = {
  item_id: string | null
  product_id: string | null
  name: string
  quantity: number
  unit_price: number
}

export type VenteRapideSnapshot = {
  amount: number
  payment_method: string
  payment_details: PaymentDetails
  items: VenteRapideSnapshotItem[]
}

export type CorrectionChange = { label: string; before: string; after: string }

type SalePayment = { amount: number | null; payment_method: string | null; payment_details: unknown }

/** Aide d'affichage seulement : la base reste seule juge. */
export function canCorrectVenteRapide(
  sale: { created_at: string | null; order_id: string | null; label_type: string | null; is_historical?: boolean | null },
  context: { roleSlug: string; sessionOpenedAt: string | null; isConsultationMode: boolean }
): boolean {
  if (context.isConsultationMode || !context.sessionOpenedAt || !sale.created_at) return false
  if (!CORRECTION_ROLES.includes(context.roleSlug)) return false
  if (sale.order_id || sale.is_historical || sale.label_type !== 'VENTE_DIRECTE') return false
  return Date.parse(sale.created_at) >= Date.parse(context.sessionOpenedAt)
}

/** Moyen principal : celui de la répartition, sinon celui de payment_method. */
export function primaryPaymentMethod(sale: SalePayment): CanonicalPaymentMethod {
  const breakdown = normalizePaymentDetails(sale.payment_details as PaymentDetails | null)
  return PAYMENT_METHODS.find(method => breakdown[method] > 0)
    ?? PAYMENT_METHODS.find(method => method === sale.payment_method)
    ?? DB_METHODS[sale.payment_method ?? '']
    ?? 'Espèces'
}

export function readSalePayment(sale: SalePayment): PaymentBreakdown {
  const breakdown = normalizePaymentDetails(sale.payment_details as PaymentDetails | null)
  if (paymentBreakdownTotal(breakdown) > 0) return breakdown
  return { ...emptyPaymentBreakdown(), [primaryPaymentMethod(sale)]: Number(sale.amount) || 0 }
}

export function isMixedPayment(sale: SalePayment): boolean {
  const breakdown = readSalePayment(sale)
  return PAYMENT_METHODS.filter(method => breakdown[method] > 0).length > 1
}

export function isValidCorrectionReason(reason: string): boolean {
  const length = reason.trim().length
  return length >= CORRECTION_REASON_MIN && length <= CORRECTION_REASON_MAX
}

function money(amount: number, currency: string): string {
  return `${amount.toLocaleString('fr-FR')} ${currency}`.trim()
}

function describePayment(snapshot: VenteRapideSnapshot, currency: string): string {
  const breakdown = readSalePayment(snapshot)
  const used = PAYMENT_METHODS.filter(method => breakdown[method] > 0)
  if (used.length <= 1) return primaryPaymentMethod(snapshot)
  return used.map(method => `${method} ${money(breakdown[method], currency)}`).join(' + ')
}

function describeItems(snapshot: VenteRapideSnapshot): string {
  return snapshot.items.map(item => `${item.quantity} × ${item.name}`).sort().join(', ')
}

/** Différences lisibles, utilisées par la fenêtre de correction et par l'historique. */
export function describeCorrection(
  before: VenteRapideSnapshot,
  after: VenteRapideSnapshot,
  currency: string
): CorrectionChange[] {
  return [
    { label: 'Produits', before: describeItems(before), after: describeItems(after) },
    { label: 'Total', before: money(Number(before.amount), currency), after: money(Number(after.amount), currency) },
    { label: 'Paiement', before: describePayment(before, currency), after: describePayment(after, currency) },
  ].filter(change => change.before !== change.after)
}
