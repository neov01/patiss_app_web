import { PAYMENT_METHODS, normalizePaymentDetails, normalizePaymentMethod, type CanonicalPaymentMethod, type PaymentDetails } from './payments'

/** Une commande encore en cours resterait marquée payée après remboursement : la base la refuse. */
const REFUNDABLE_ORDER_STATUSES = new Set(['delivered', 'completed', 'cancelled'])

type OrderSummary = { order_number: string | null; status: string | null; deleted_at: string | null }

export type RefundCandidateRow = {
  id: string
  created_at: string | null
  client_name: string | null
  reference_code: string | null
  amount: number
  payment_method: string | null
  payment_details: PaymentDetails | null
  order_id: string | null
  orders: OrderSummary | OrderSummary[] | null
}

export type RefundRow = { refund_of_transaction_id: string | null; amount: number }

export type RefundableSale = {
  id: string
  createdAt: string | null
  clientName: string
  reference: string
  amount: number
  refunded: number
  remaining: number
  defaultMethod: CanonicalPaymentMethod
}

/** Moyen d'origine ; pour un paiement mixte (stocké « cash »), la plus grosse part. */
export function defaultRefundMethod(
  paymentMethod: string | null,
  details: PaymentDetails | null
): CanonicalPaymentMethod {
  const breakdown = normalizePaymentDetails(details)
  const largest = PAYMENT_METHODS.reduce((best, method) => (breakdown[method] > breakdown[best] ? method : best))
  return breakdown[largest] > 0 ? largest : normalizePaymentMethod(paymentMethod)
}

export function toRefundableSales(rows: RefundCandidateRow[], refunds: RefundRow[]): RefundableSale[] {
  const refundedById = new Map<string, number>()
  for (const refund of refunds) {
    if (!refund.refund_of_transaction_id) continue
    const previous = refundedById.get(refund.refund_of_transaction_id) ?? 0
    refundedById.set(refund.refund_of_transaction_id, previous + Math.abs(Number(refund.amount) || 0))
  }

  return rows.flatMap(row => {
    const order = Array.isArray(row.orders) ? row.orders[0] : row.orders
    if (row.order_id && (!order || order.deleted_at || !REFUNDABLE_ORDER_STATUSES.has(order.status ?? ''))) return []

    const amount = Number(row.amount) || 0
    const refunded = refundedById.get(row.id) ?? 0
    const remaining = amount - refunded
    if (remaining <= 0) return []

    return [{
      id: row.id,
      createdAt: row.created_at,
      clientName: row.client_name || 'Vente vitrine',
      reference: order?.order_number || row.reference_code || row.id.slice(0, 8).toUpperCase(),
      amount,
      refunded,
      remaining,
      defaultMethod: defaultRefundMethod(row.payment_method, row.payment_details),
    }]
  })
}

type DbError = { code?: string; message?: string }

/** Les codes PR… sont des refus métier rédigés pour l'utilisateur ; le reste est technique. */
export function refundErrorMessage(error: DbError): string {
  if (error.code?.startsWith('PR') && error.message) return error.message
  return "Le remboursement n'a pas été enregistré. Réessayez."
}

/** Message clair quand la base refuse de supprimer une vente déjà remboursée. */
export function refundedSaleDeleteMessage(error: DbError): string | null {
  return error.message?.includes('transactions_refund_of_transaction_id_fkey')
    ? 'Cette vente a été remboursée : elle ne peut plus être supprimée.'
    : null
}
