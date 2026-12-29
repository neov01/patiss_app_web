'use server'

import { AuthContextError, requireOpenSalesSession, requireRoleContext } from '@/lib/auth/organization-context'
import { addLoyaltyPoints, calculateLoyaltyPoints } from '@/lib/domain/loyalty'
import { getFinalPaymentMethod, type PaymentDetails } from '@/lib/domain/payments'
import { getPhoneSearchCandidates, normalizeCustomerPhone } from '@/lib/domain/phone'
import { buildIlikeOrFilter } from '@/lib/domain/postgrest-search'
import { refundErrorMessage, toRefundableSales, type RefundableSale, type RefundCandidateRow } from '@/lib/domain/refunds'
import { PaymentMethod } from '@/lib/schemas/transactions'
import { revalidatePath } from 'next/cache'
import { z } from 'zod'

type EncaisserAtomicArgs = {
    p_transaction_id: string
    p_organization_id: string
    p_order_id: string | null
    p_customer_id: string | null
    p_client_name: string
    p_amount: number
    p_payment_method: string
    p_payment_details: PaymentDetails
    p_label_type: string
    p_created_by: string
    p_items: Array<{
        item_id: string | null
        product_id: string | null
        name: string
        quantity: number
        unit_price: number
    }>
}

type EncaisserRpcClient = {
    rpc(
        fn: 'encaisser_atomic',
        args: EncaisserAtomicArgs
    ): Promise<{ data: string | null; error: { message?: string } | null }>
}

type EncaisserPayload = {
    id?: string
    order_id: string | null
    customer_id?: string | null
    client_name: string
    client_phone?: string
    amount: number
    payment_method: string
    payment_details?: PaymentDetails
    items: Array<{
        id?: string
        product_id: string | null
        name: string
        quantity: number
        unit_price: number
    }>
}

export async function encaisserTransaction(payload: EncaisserPayload) {
    try {
        const context = await requireRoleContext(['gerant', 'super_admin', 'vendeur'])
        await requireOpenSalesSession(context)
        const { supabase, userId, organizationId: orgId } = context

        const labelType = payload.order_id ? 'SOLDE' : 'VENTE_DIRECTE'
        const finalPaymentMethod = getFinalPaymentMethod(payload.payment_method, payload.payment_details)
        const transactionId = payload.id ?? crypto.randomUUID()

        // Auto-enregistrement client : si pas de customer_id mais qu'un téléphone est fourni,
        // on cherche ou crée le client silencieusement pour alimenter le CRM & la fidélité.
        let resolvedCustomerId = payload.customer_id || null
        const clientPhone = normalizeCustomerPhone(payload.client_phone)

        if (!resolvedCustomerId && clientPhone && payload.client_name !== 'Vente vitrine') {
            const phoneCandidates = getPhoneSearchCandidates(payload.client_phone)

            const { data: existingCustomer } = await supabase
                .from('customers')
                .select('id')
                .eq('organization_id', orgId)
                .in('phone', phoneCandidates)
                .limit(1)
                .maybeSingle()

            if (existingCustomer) {
                resolvedCustomerId = existingCustomer.id
            } else {
                const { data: newCustomer } = await supabase
                    .from('customers')
                    .insert({
                        name: payload.client_name,
                        phone: clientPhone,
                        organization_id: orgId,
                    })
                    .select('id')
                    .single()
                resolvedCustomerId = newCustomer?.id ?? null
            }
        }

        // Encaissement atomique : transaction + items + stock en une seule opération PostgreSQL
        const { error: atomicError } = await (supabase as unknown as EncaisserRpcClient).rpc('encaisser_atomic', {
            p_transaction_id: transactionId,
            p_organization_id: orgId,
            p_order_id: payload.order_id,
            p_customer_id: resolvedCustomerId,
            p_client_name: payload.client_name,
            p_amount: payload.amount,
            p_payment_method: finalPaymentMethod,
            p_payment_details: payload.payment_details || {},
            p_label_type: labelType,
            p_created_by: userId,
            p_items: payload.items.map(item => ({
                item_id: item.id ?? null,
                product_id: item.product_id,
                name: item.name,
                quantity: item.quantity,
                unit_price: item.unit_price,
            }))
        })

        if (atomicError) {
            console.error("Erreur encaissement atomique:", atomicError)
            const isDuplicate = atomicError.message?.includes('duplicate key') || 
                                (atomicError as { code?: string }).code === '23505'
            if (isDuplicate) {
                // Un 23505 n'est un succès que s'il s'agit d'un rejeu du même id
                // (idempotence) : la vente doit alors exister dans l'organisation.
                // Sinon, rien n'a été enregistré : on remonte une erreur claire
                // au lieu d'un faux succès qui ferait perdre la vente.
                const { data: existing, error: lookupError } = await supabase
                    .from('transactions')
                    .select('id')
                    .eq('id', transactionId)
                    .eq('organization_id', orgId)
                    .maybeSingle()
                if (!lookupError && existing) {
                    return { success: true }
                }
                return { error: "La vente n'a pas été enregistrée (conflit de doublon). Veuillez réessayer." }
            }
            const isStockError = atomicError.message?.includes('Stock insuffisant')
            return { error: isStockError ? atomicError.message : "Erreur lors de l'encaissement" }
        }

        // 4. Créditer les points de fidélité (1 point par 1000 FCFA)
        // Exécuté après l'encaissement car non critique pour l'atomicité
        if (resolvedCustomerId && payload.amount > 0) {
            const pointsToAdd = calculateLoyaltyPoints(payload.amount)
            if (pointsToAdd > 0) {
                const { data: cust } = await supabase
                    .from('customers')
                    .select('loyalty_points, lifetime_points')
                    .eq('id', resolvedCustomerId)
                    .eq('organization_id', orgId)
                    .single()
                if (cust) {
                    await supabase.from('customers').update({
                        loyalty_points: addLoyaltyPoints(cust.loyalty_points, pointsToAdd),
                        lifetime_points: addLoyaltyPoints(cust.lifetime_points, pointsToAdd),
                    })
                        .eq('id', resolvedCustomerId)
                        .eq('organization_id', orgId)
                }
            }
        }

        revalidatePath('/caisse')
        revalidatePath('/dashboard')
        revalidatePath('/catalogue')

        return { success: true }
    } catch (e: unknown) {
        if (e instanceof AuthContextError) return { error: e.message }
        const msg = e instanceof Error ? e.message : 'Erreur inattendue'
        console.error("Erreur inattendue :", msg)
        return { error: "Erreur inattendue" }
    }
}

const RefundSchema = z.object({
    refundId: z.string().uuid(),
    originalTransactionId: z.string().uuid(),
    amount: z.number().positive(),
    reason: z.string().trim().min(3).max(500),
    paymentMethod: PaymentMethod,
})

type RefundRpcClient = {
    rpc(
        fn: 'rembourser_transaction_atomic',
        args: {
            p_refund_id: string
            p_transaction_id: string
            p_amount: number
            p_payment_method: string
            p_reason: string
            p_actor_id: string
        }
    ): Promise<{ data: string | null; error: { code?: string; message?: string } | null }>
}

/**
 * Enregistre un remboursement. Le plafond, le rôle et l'organisation sont vérifiés
 * par la RPC, seule autorisée à écrire un REMBOURSEMENT. `refundId` est généré par
 * l'écran : un double envoi ne rembourse qu'une fois.
 */
export async function rembourserTransaction(payload: z.input<typeof RefundSchema>) {
    try {
        const context = await requireRoleContext(['gerant', 'super_admin'])
        await requireOpenSalesSession(context)

        const parsed = RefundSchema.safeParse(payload)
        if (!parsed.success) return { error: 'Remboursement invalide : vérifiez le montant, le moyen de paiement et le motif (3 caractères minimum).' }

        const { refundId, originalTransactionId, amount, reason, paymentMethod } = parsed.data
        const { error } = await (context.supabase as unknown as RefundRpcClient).rpc('rembourser_transaction_atomic', {
            p_refund_id: refundId,
            p_transaction_id: originalTransactionId,
            p_amount: amount,
            p_payment_method: paymentMethod,
            p_reason: reason,
            // Session kiosque : auth.uid() est NULL en base, l'acteur vient du serveur.
            p_actor_id: context.userId,
        })

        if (error) {
            console.error('Erreur remboursement:', error.code)
            return { error: refundErrorMessage(error) }
        }

        revalidatePath('/caisse')
        revalidatePath('/dashboard')
        revalidatePath('/commandes')
        return { success: true }
    } catch (e: unknown) {
        if (e instanceof AuthContextError) return { error: e.message }
        console.error('Erreur remboursement inattendue')
        return { error: "Le remboursement n'a pas été enregistré. Réessayez." }
    }
}

const REFUNDABLE_SALES_LIMIT = 100

/** Ventes récentes encore remboursables, ou recherche par client, référence ou numéro de commande. */
export async function getRefundableSales(search = ''): Promise<{ sales: RefundableSale[] } | { error: string }> {
    try {
        const { supabase, organizationId } = await requireRoleContext(['gerant', 'super_admin'])

        let query = supabase
            .from('transactions')
            .select('id, created_at, client_name, reference_code, amount, payment_method, payment_details, order_id, orders(order_number, status, deleted_at)')
            .eq('organization_id', organizationId)
            .in('label_type', ['ACOMPTE', 'SOLDE', 'VENTE_DIRECTE'])
            .eq('is_historical', false)
            .is('deleted_at', null)
            .gt('amount', 0)

        const term = search.trim().slice(0, 80)
        if (term.length >= 2) {
            const filters = [buildIlikeOrFilter(['client_name', 'reference_code'], term)]
            const orderFilter = buildIlikeOrFilter(['order_number'], term)
            if (orderFilter) {
                const { data: orders } = await supabase
                    .from('orders')
                    .select('id')
                    .eq('organization_id', organizationId)
                    .or(orderFilter)
                    .limit(20)
                if (orders?.length) filters.push(`order_id.in.(${orders.map(order => order.id).join(',')})`)
            }
            const orFilter = filters.filter(Boolean).join(',')
            if (orFilter) query = query.or(orFilter)
        }

        const { data: rows, error } = await query
            .order('created_at', { ascending: false })
            .limit(REFUNDABLE_SALES_LIMIT)
        if (error) return { error: 'Impossible de charger les ventes.' }
        if (!rows?.length) return { sales: [] }

        const { data: refunds, error: refundsError } = await supabase
            .from('transactions')
            .select('refund_of_transaction_id, amount')
            .eq('organization_id', organizationId)
            .in('refund_of_transaction_id', rows.map(row => row.id))
        if (refundsError) return { error: 'Impossible de charger les remboursements.' }

        return { sales: toRefundableSales(rows as unknown as RefundCandidateRow[], refunds ?? []) }
    } catch (e: unknown) {
        if (e instanceof AuthContextError) return { error: e.message }
        return { error: 'Impossible de charger les ventes.' }
    }
}

export async function finaliserCommandeDejaPayee(orderId: string) {
    try {
        const context = await requireRoleContext(['gerant', 'super_admin', 'vendeur'])
        await requireOpenSalesSession(context)
        const { supabase, organizationId } = context

        const { error } = await supabase
            .from('orders')
            .update({ status: 'completed' })
            .eq('id', orderId)
            .eq('organization_id', organizationId)

        if (error) {
            console.error("Erreur finalisation commande:", error)
            return { error: "Erreur lors de la finalisation" }
        }

        revalidatePath('/caisse')
        revalidatePath('/dashboard')
        return { success: true }
    } catch (e: unknown) {
        if (e instanceof AuthContextError) return { error: e.message }
        const msg = e instanceof Error ? e.message : 'Erreur inattendue'
        console.error("Erreur inattendue :", msg)
        return { error: "Erreur inattendue" }
    }
}
