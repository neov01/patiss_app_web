'use server'

import { revalidatePath } from 'next/cache'
import { z } from 'zod'
import { AuthContextError, requireOpenSalesSession, requireRoleContext } from '@/lib/auth/organization-context'
import {
  CORRECTION_REASON_MAX,
  CORRECTION_REASON_MIN,
  type VenteRapideSnapshot,
} from '@/lib/domain/vente-rapide-correction'
import { ensureActiveSubscription } from '@/lib/utils/subscription'

const GENERIC_ERROR = "La correction n'a pas été enregistrée. Réessayez."

const quantity = z.number().int().min(1).max(9999)
const amount = z.number().min(0).optional()

const correctionSchema = z.object({
  transactionId: z.string().uuid(),
  // Transmis tel quel : passer par Date perdrait les microsecondes du jeton.
  expectedCorrectedAt: z.string().min(1).nullable(),
  paymentMethod: z.enum(['Espèces', 'Orange Money', 'Wave', 'MTN MOMO', 'Moov Money']),
  paymentDetails: z.object({
    'Espèces': amount,
    'Orange Money': amount,
    Wave: amount,
    'MTN MOMO': amount,
    'Moov Money': amount,
  }).strict(),
  items: z.array(z.union([
    z.object({ item_id: z.string().uuid(), quantity }).strict(),
    z.object({ product_id: z.string().uuid(), quantity }).strict(),
  ])).min(1).max(100),
  reason: z.string().trim().min(CORRECTION_REASON_MIN).max(CORRECTION_REASON_MAX),
}).strict()

export type VenteRapideCorrectionEntry = {
  id: string
  transaction_id: string
  reference_code: string
  corrected_by_name: string
  reason: string
  before_snapshot: VenteRapideSnapshot
  after_snapshot: VenteRapideSnapshot
  created_at: string
}

export async function corrigerVenteRapide(input: unknown): Promise<{ success: true } | { error: string }> {
  const parsed = correctionSchema.safeParse(input)
  if (!parsed.success) return { error: 'Vérifiez les produits, le paiement et le motif.' }

  try {
    await ensureActiveSubscription()
    const context = await requireRoleContext(['vendeur', 'gerant', 'super_admin'])
    await requireOpenSalesSession(context)

    const { error } = await context.supabase.rpc('corriger_vente_rapide_atomic', {
      p_transaction_id: parsed.data.transactionId,
      p_expected_corrected_at: parsed.data.expectedCorrectedAt,
      p_payment_details: parsed.data.paymentDetails,
      p_payment_method: parsed.data.paymentMethod,
      p_items: parsed.data.items,
      p_reason: parsed.data.reason,
      // Session kiosque : la base ne voit aucun compte, l'employé vient du jeton vérifié.
      p_actor_id: context.userId,
    })

    if (error) {
      // PC… : erreurs métier de la RPC ; PR009 : vente déjà remboursée au-delà du nouveau total.
      if (error.code?.startsWith('PC') || error.code === 'PR009') return { error: error.message }
      console.error('[vente-rapide] correction refusée par la base', { code: error.code })
      return { error: GENERIC_ERROR }
    }

    for (const path of ['/commandes', '/caisse', '/dashboard', '/catalogue']) revalidatePath(path)
    return { success: true }
  } catch (e: unknown) {
    if (e instanceof AuthContextError) return { error: e.message }
    console.error('[vente-rapide] correction impossible')
    return { error: GENERIC_ERROR }
  }
}

export async function getVenteRapideCorrections(
  filters: { page?: number; pageSize?: number } = {}
): Promise<{ entries: VenteRapideCorrectionEntry[]; count: number; hasMore: boolean } | { error: string }> {
  try {
    const { supabase, organizationId } = await requireRoleContext(['gerant', 'super_admin'])
    const page = Math.max(1, Math.trunc(filters.page ?? 1))
    const pageSize = Math.min(100, Math.max(1, Math.trunc(filters.pageSize ?? 30)))
    const from = (page - 1) * pageSize
    const to = from + pageSize - 1

    const { data, error, count } = await supabase
      .from('vente_rapide_corrections')
      .select('id, transaction_id, reference_code, corrected_by_name, reason, before_snapshot, after_snapshot, created_at', { count: 'exact' })
      .eq('organization_id', organizationId)
      .order('created_at', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to)

    if (error) return { error: "L'historique des corrections est indisponible." }
    return {
      entries: (data ?? []) as unknown as VenteRapideCorrectionEntry[],
      count: count ?? 0,
      hasMore: (count ?? 0) > to + 1,
    }
  } catch (e: unknown) {
    if (e instanceof AuthContextError) return { error: e.message }
    return { error: "L'historique des corrections est indisponible." }
  }
}
