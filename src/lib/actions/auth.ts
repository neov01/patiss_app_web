'use server'

import { cookies } from 'next/headers'
import bcrypt from 'bcryptjs'
import type { Profile } from '@/types/supabase'
import { requireOrgRole } from '@/lib/auth/organization-context'
import { createKioskToken, createShopToken, SHOP_TOKEN_TTL_MS, verifyKioskToken, verifyShopToken } from '@/lib/kiosk-token'

const SHOP_COOKIE = 'kiosk_shop'
// Les gérants se connectent avec leur email et leur mot de passe, jamais par PIN.
const KIOSK_ROLES = ['vendeur', 'patissier']

export type KioskProfile = Pick<Profile, 'id' | 'full_name' | 'role_slug' | 'avatar_url'>

type KioskResult<T = object> =
    | ({ success: true; error?: undefined; needsShopCode?: undefined } & T)
    | { success?: undefined; error: string; needsShopCode?: true }

const SHOP_CODE_REQUIRED: KioskResult<never> = { error: 'Saisissez le code de votre boutique.', needsShopCode: true }

async function rememberShop(orgId: string) {
    const cookieStore = await cookies()
    cookieStore.set(SHOP_COOKIE, createShopToken(orgId), {
        httpOnly: true,
        secure: process.env.NODE_ENV === 'production',
        sameSite: 'strict',
        path: '/',
        maxAge: SHOP_TOKEN_TTL_MS / 1000,
    })
}

async function getAuthorizedShop() {
    const token = (await cookies()).get(SHOP_COOKIE)?.value
    return token ? verifyShopToken(token) : null
}

export async function loginWithPin(profileId: string, pin: string): Promise<KioskResult> {
    const shopId = await getAuthorizedShop()
    if (!shopId) return SHOP_CODE_REQUIRED

    const { createClient: createAdminClient } = await import('@supabase/supabase-js')
    const supabaseAdmin = createAdminClient(
        process.env.NEXT_PUBLIC_SUPABASE_URL!,
        process.env.SUPABASE_SERVICE_ROLE_KEY!
    )

    const { data: profile, error } = await supabaseAdmin
        .from('profiles')
        .select('pin_code, role_slug, is_active')
        .eq('id', profileId)
        .eq('organization_id', shopId)
        .single()

    if (error || !profile) return { error: 'Profil introuvable.' }
    if (!KIOSK_ROLES.includes(profile.role_slug)) {
        return { error: 'Connectez-vous avec votre email et votre mot de passe.' }
    }
    if (!profile.is_active) return { error: 'Profil inactif.' }
    if (!profile.pin_code) return { error: 'Aucun code PIN configuré pour ce profil.' }

    const isMatch = await bcrypt.compare(pin, profile.pin_code)
    if (!isMatch) return { error: 'Code PIN incorrect.' }

    // Token signé HMAC contenant userId + orgId pour prévenir toute falsification
    const token = createKioskToken(profileId, shopId)

    const cookieStore = await cookies()
    cookieStore.set('kiosk_token', token, {
        httpOnly: true,
        secure: process.env.NODE_ENV === 'production',
        sameSite: 'strict',
        path: '/',
        maxAge: 60 * 60 * 8, // 8 heures max
    })
    // Supprimer l'ancien cookie non signé si présent
    cookieStore.set('kiosk_user_id', '', { path: '/', maxAge: 0 })

    await rememberShop(shopId)

    return { success: true }
}

export async function logoutKiosk() {
    const cookieStore = await cookies()
    // L'employé suivant doit retrouver l'écran de sa boutique sans ressaisir le code.
    const kioskToken = cookieStore.get('kiosk_token')?.value
    const claims = kioskToken ? verifyKioskToken(kioskToken) : null
    if (claims) await rememberShop(claims.orgId)

    cookieStore.set('kiosk_token', '', { path: '/', maxAge: 0, expires: new Date(0) })
    cookieStore.set('kiosk_user_id', '', { path: '/', maxAge: 0, expires: new Date(0) })
    return { success: true }
}

/** Autorise cet appareil à afficher le kiosque de la boutique du gérant connecté. */
export async function openKioskForMyShop() {
    try {
        const { organizationId } = await requireOrgRole(['gerant', 'super_admin'])
        await rememberShop(organizationId)
        return { success: true }
    } catch (err: unknown) {
        return { error: err instanceof Error ? err.message : 'Accès refusé' }
    }
}

export async function verifyKioskCode(code: string) {
    const { createClient: createAdminClient } = await import('@supabase/supabase-js')
    const supabaseAdmin = createAdminClient(
        process.env.NEXT_PUBLIC_SUPABASE_URL!,
        process.env.SUPABASE_SERVICE_ROLE_KEY!
    )

    const { data: org, error } = await supabaseAdmin
        .from('organizations')
        .select('id, name')
        .eq('kiosk_code', code.trim().toUpperCase())
        .single()
        
    if (error || !org) {
        console.error('Kiosk verification error:', error?.message)
        return { error: 'Code Boutique incorrect ou introuvable.' }
    }
    await rememberShop(org.id)
    return { success: true, orgId: org.id, orgName: org.name }
}

export async function getKioskProfiles(orgId: string): Promise<KioskResult<{ profiles: KioskProfile[] }>> {
    const shopId = await getAuthorizedShop()
    if (!shopId || shopId !== orgId) return SHOP_CODE_REQUIRED

    // Uses service role to bypass RLS since the user is not yet logged in here
    const { createClient: createAdminClient } = await import('@supabase/supabase-js')
    const supabaseAdmin = createAdminClient(
        process.env.NEXT_PUBLIC_SUPABASE_URL!,
        process.env.SUPABASE_SERVICE_ROLE_KEY!
    )
    
    const { data, error } = await supabaseAdmin
        .from('profiles')
        .select('id, full_name, role_slug, avatar_url')
        .eq('is_active', true)
        .eq('organization_id', shopId)
        .in('role_slug', KIOSK_ROLES)
        .order('full_name')
        
    if (error) return { error: error.message }
    return { success: true, profiles: data }
}
