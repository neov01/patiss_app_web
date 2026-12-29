import { createClient } from '@/lib/supabase/server'
import { getOrderDeletionAudit } from '@/lib/actions/orders'
import AuditTabs from '@/components/orders/AuditTabs'
import VenteRapideCorrectionsList from '@/components/orders/VenteRapideCorrectionsList'
import { getVenteRapideCorrections } from '@/lib/actions/vente-rapide-corrections'
import OrderAuditClient from '@/components/orders/OrderAuditClient'

export default async function CommandesAuditPage() {
    const supabase = await createClient()
    const { data: { user } } = await supabase.auth.getUser()
    if (!user) return null

    const { data: profile } = await supabase
        .from('profiles')
        .select('role_slug, organizations(currency_symbol)')
        .eq('id', user.id)
        .single()

    if (!profile || !['vendeur', 'gerant', 'super_admin'].includes(profile.role_slug)) {
        return (
            <div style={{ padding: '32px', textAlign: 'center', color: 'var(--color-muted)' }}>
                Accès réservé aux vendeurs et gérants.
            </div>
        )
    }

    const result = await getOrderDeletionAudit({ page: 1, pageSize: 30 })

    if ('error' in result) {
        return (
            <div style={{ padding: '32px', textAlign: 'center', color: 'var(--color-error)' }}>
                {result.error}
            </div>
        )
    }

    const deletions = (
        <OrderAuditClient
            initialEntries={result.entries}
            initialCount={result.count}
            initialHasMore={result.hasMore}
        />
    )
    if (profile.role_slug === 'vendeur') return deletions

    const organization = Array.isArray(profile.organizations) ? profile.organizations[0] : profile.organizations
    const corrections = await getVenteRapideCorrections({ page: 1, pageSize: 30 })

    return (
        <AuditTabs
            deletions={deletions}
            corrections={'error' in corrections ? (
                <p role="alert" style={{ padding: '32px', textAlign: 'center', color: 'var(--color-error)' }}>{corrections.error}</p>
            ) : (
                <VenteRapideCorrectionsList
                    initialEntries={corrections.entries}
                    initialCount={corrections.count}
                    initialHasMore={corrections.hasMore}
                    currency={organization?.currency_symbol ?? 'FCFA'}
                />
            )}
        />
    )
}
