import 'server-only'
import { createHmac, timingSafeEqual } from 'crypto'

const ALGORITHM = 'sha256'
const TOKEN_TTL_MS = 8 * 60 * 60 * 1000 // 8 heures
export const SHOP_TOKEN_TTL_MS = 30 * 24 * 60 * 60 * 1000 // 30 jours
// Préfixe signé : un jeton de boutique ne peut pas servir de session employé, ni l'inverse.
const SHOP_SCOPE = 'shop:'

export interface KioskClaims {
  userId: string
  orgId: string
  iat: number
}

function getSecret(): string {
  const secret = process.env.CRON_SECRET
  if (!secret || secret.length < 20) {
    throw new Error('CRON_SECRET manquant ou trop court pour signer les tokens kiosque')
  }
  return secret
}

function sign(payload: string): string {
  return createHmac(ALGORITHM, getSecret()).update(payload).digest('base64url')
}

function encode(claims: object, scope = ''): string {
  const payload = Buffer.from(JSON.stringify(claims)).toString('base64url')
  return `${payload}.${sign(scope + payload)}`
}

function decode<T extends { iat: number }>(token: string, ttlMs: number, scope = ''): T | null {
  try {
    const dotIdx = token.lastIndexOf('.')
    if (dotIdx === -1) return null

    const payload = token.slice(0, dotIdx)
    const receivedSig = token.slice(dotIdx + 1)
    const expectedSig = sign(scope + payload)

    // Comparaison en temps constant pour éviter les timing attacks
    if (!timingSafeEqual(Buffer.from(receivedSig), Buffer.from(expectedSig))) {
      return null
    }

    const claims: T = JSON.parse(Buffer.from(payload, 'base64url').toString())

    // Vérifier l'expiration
    if (Date.now() - claims.iat > ttlMs) return null

    return claims
  } catch {
    return null
  }
}

export function createKioskToken(userId: string, orgId: string): string {
  const claims: KioskClaims = { userId, orgId, iat: Date.now() }
  return encode(claims)
}

export function verifyKioskToken(token: string): KioskClaims | null {
  return decode<KioskClaims>(token, TOKEN_TTL_MS)
}

/** Preuve qu'un appareil est autorisé à afficher le kiosque d'une boutique. */
export function createShopToken(orgId: string): string {
  return encode({ orgId, iat: Date.now() }, SHOP_SCOPE)
}

export function verifyShopToken(token: string): string | null {
  return decode<{ orgId: string; iat: number }>(token, SHOP_TOKEN_TTL_MS, SHOP_SCOPE)?.orgId ?? null
}
