import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('server-only', () => ({}))

import { createKioskToken, createShopToken, verifyKioskToken, verifyShopToken } from './kiosk-token'

const DAY = 24 * 60 * 60 * 1000

describe('jeton de boutique', () => {
  beforeEach(() => {
    vi.stubEnv('CRON_SECRET', 'secret-de-test-suffisamment-long')
    vi.useFakeTimers()
  })
  afterEach(() => {
    vi.useRealTimers()
    vi.unstubAllEnvs()
  })

  it('redonne la boutique pour laquelle il a été signé', () => {
    expect(verifyShopToken(createShopToken('org-1'))).toBe('org-1')
  })

  it('est refusé si la boutique est modifiée', () => {
    const signature = createShopToken('org-1').split('.')[1]
    const payload = createShopToken('org-2').split('.')[0]
    expect(verifyShopToken(`${payload}.${signature}`)).toBeNull()
  })

  it('expire après 30 jours', () => {
    const token = createShopToken('org-1')
    vi.advanceTimersByTime(29 * DAY)
    expect(verifyShopToken(token)).toBe('org-1')
    vi.advanceTimersByTime(2 * DAY)
    expect(verifyShopToken(token)).toBeNull()
  })

  it('ne peut pas servir de session employé, ni l’inverse', () => {
    expect(verifyKioskToken(createShopToken('org-1'))).toBeNull()
    expect(verifyShopToken(createKioskToken('employe-1', 'org-1'))).toBeNull()
  })

  it('laisse valides les sessions employé', () => {
    expect(verifyKioskToken(createKioskToken('employe-1', 'org-1'))).toMatchObject({ userId: 'employe-1', orgId: 'org-1' })
  })
})
