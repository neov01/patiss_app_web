import { redirect } from 'next/navigation'
import { cookies } from 'next/headers'
import { createClient } from '@/lib/supabase/server'
import { verifyKioskToken } from '@/lib/kiosk-token'
import DashboardSidebar from '@/components/layout/DashboardSidebar'
import AutoLockProvider from '@/components/auth/AutoLockProvider'
import { checkSubscriptionStatus } from '@/lib/utils/subscription'
import { getOpenSession } from '@/lib/actions/sessions'
import SessionMaster from '@/components/layout/SessionMaster'
import RealtimeSync from '@/components/shared/RealtimeSync'
import { CurrencyProvider } from '@/providers/CurrencyProvider'
import { toSidebarProfile, type SidebarProfileSource } from '@/lib/domain/sidebar-profile'
import FloatingMascot from '@/components/dashboard/FloatingMascot'

import NetworkStatusBar from '@/components/layout/NetworkWrapper'
import OfflineProvider from '@/components/providers/OfflineProvider'

const PROFILE_COLUMNS = 'id, organization_id, full_name, role_slug, avatar_url, theme_color, auto_lock_seconds, phone, hire_date, contract_type, base_salary, can_import_history, organizations(name, currency_symbol)'

type OrganizationRelation = { name: string; currency_symbol: string } | { name: string; currency_symbol: string }[] | null

interface DashboardProfileContext {
    id: string
    role_slug: string
    organization_id: string | null
    auto_lock_seconds: number | null
    theme_color: string | null
    organizations: OrganizationRelation
}

type LayoutProfile = SidebarProfileSource & { organizations: OrganizationRelation }

function getOrganization(organization: OrganizationRelation) {
    return Array.isArray(organization) ? organization[0] : organization
}

export default async function DashboardLayout({ children }: { children: React.ReactNode }) {
    const supabase = await createClient()
    const { data: { user } } = await supabase.auth.getUser()
    const cookieStore = await cookies()
    
    const kioskToken = cookieStore.get('kiosk_token')?.value
    const claims = kioskToken ? verifyKioskToken(kioskToken) : null
    const kioskUserId = claims?.userId

    if (!user && !kioskUserId) redirect('/login')

    // 1. Fetch the REAL authenticated user's profile (the admin/manager) or the kiosk profile
    let adminProfile = null
    if (user) {
        const { data: profile } = await supabase
            .from('profiles')
            .select(PROFILE_COLUMNS)
            .eq('id', user.id)
            .single<LayoutProfile>()
        adminProfile = profile
    }

    // 2. Determine the profile to display (start with admin, override if kiosk)
    let displayProfile = adminProfile
    
    if (kioskUserId) {
        // Use admin client to reliably fetch kiosk profile since there's no auth session
        const { createClient: createAdminClient } = await import('@supabase/supabase-js')
        const supabaseAdmin = createAdminClient(
            process.env.NEXT_PUBLIC_SUPABASE_URL!,
            process.env.SUPABASE_SERVICE_ROLE_KEY!
        )
        const { data: kioskProfile } = await supabaseAdmin
            .from('profiles')
            .select(PROFILE_COLUMNS)
            .eq('id', kioskUserId)
            .single<LayoutProfile>()
        
        if (kioskProfile) {
            displayProfile = kioskProfile
            // If the manager isn't logged in, use the kiosk profile as the 'primary' session
            if (!adminProfile) adminProfile = kioskProfile
        }
    }

    if (!displayProfile) redirect('/login')

    // 1.1 Check subscription status for the organization
    const { isExpired } = await checkSubscriptionStatus()

    // Fetch active sales session
    const typedDisplayProfile = displayProfile as DashboardProfileContext
    const organization = getOrganization(typedDisplayProfile.organizations)
    const openSession = await getOpenSession()
    const currency = organization?.currency_symbol || ''

    return (
        <CurrencyProvider currency={currency}>
        <OfflineProvider>
            <AutoLockProvider
                autoLockSeconds={typedDisplayProfile.auto_lock_seconds ?? 0}
                themeColor={typedDisplayProfile.theme_color}
                userId={typedDisplayProfile.id}
                role={typedDisplayProfile.role_slug}
                organizationId={typedDisplayProfile.organization_id!}
                isKiosk={!!kioskUserId}
            >
                <div style={{ display: 'flex', minHeight: '100dvh', background: 'var(--color-bg)' }}>
                    <RealtimeSync organizationId={displayProfile.organization_id!} />
                    {isExpired && (
                        <div style={{
                            position: 'fixed',
                            top: 0,
                            left: 0,
                            right: 0,
                            backgroundColor: '#ef4444',
                            color: 'white',
                            textAlign: 'center',
                            padding: '8px',
                            zIndex: 9999,
                            fontSize: '14px',
                            fontWeight: 'bold'
                        }}>
                            ⚠️ Abonnement expiré — Mode lecture seule activé. Veuillez contacter le support ou renouveler votre offre.
                        </div>
                    )}
                    <DashboardSidebar
                        profile={toSidebarProfile(displayProfile)}
                        adminProfileId={adminProfile?.id}
                        organization={{ name: organization?.name ?? '', currency_symbol: currency }}
                        isKiosk={!!kioskUserId}
                    />
                    <div style={{ flex: 1, display: 'flex', flexDirection: 'column', minWidth: 0, height: '100dvh', overflow: 'hidden' }}>
                        <NetworkStatusBar />
                        <main style={{ 
                            flex: 1, 
                            minWidth: 0, 
                            padding: '24px', 
                            paddingTop: isExpired ? '60px' : '24px',
                            paddingBottom: '120px',
                            overflowY: 'auto' 
                        }}>
                            <SessionMaster 
                                initialSession={openSession} 
                                role={displayProfile.role_slug}
                            >
                                {children}
                            </SessionMaster>
                        </main>
                    </div>
                    <FloatingMascot
                        currency={currency}
                        organizationId={typedDisplayProfile.organization_id!}
                        userRole={typedDisplayProfile.role_slug}
                    />
                </div>
            </AutoLockProvider>
        </OfflineProvider>
        </CurrencyProvider>
    )
}
