// src/lib/actions/session-utils.test.ts
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { callsTo, createSupabaseFake, hasOp, isSingle, type FakeResult } from '@/test/supabase-fake'

const state = vi.hoisted(() => {
  process.env.RESEND_API_KEY = 're_test_cle_factice_123'
  process.env.REPORT_DEV_EMAIL = 'dev@test.local'
  process.env.ENVIRONMENT = 'development'
  return {
    client: null as unknown,
    send: null as unknown as (...args: unknown[]) => Promise<{ data: unknown; error: { message: string } | null }>,
  }
})

vi.mock('@supabase/supabase-js', () => ({ createClient: () => state.client }))
vi.mock('resend', () => ({
  Resend: class {
    emails = { send: (...args: unknown[]) => state.send(...args) }
  },
}))

import { closeSingleSession, type SessionResult } from './session-utils'

const SESSION: SessionResult = {
  id: 'session-1',
  organization_id: 'org-1',
  opened_at: '2026-11-14T07:00:00.000Z',
  opened_by: null,
  organizations: { name: 'Pâtisserie Démo', currency_symbol: 'FCFA' },
}

const managerProfiles = () => createSupabaseFake({
  profiles: call => (isSingle(call)
    ? { data: { id: 'manager-1', full_name: 'Koffi', role_slug: 'gerant' }, error: null }
    : { data: [], error: null }),
})

describe('closeSingleSession : périmètre des encaissements (D1)', () => {
  let fake: ReturnType<typeof createSupabaseFake>

  beforeEach(() => {
    fake = managerProfiles()
    state.client = fake.client
    state.send = vi.fn(async () => ({ data: { id: 'email-1' }, error: null }))
  })

  it('exclut les transactions historiques et celles datées après la clôture', async () => {
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result.success).toBe(true)
    const [tx] = callsTo(fake.calls, 'transactions')
    expect(hasOp(tx, 'eq', ['organization_id', 'org-1'])).toBe(true)
    expect(hasOp(tx, 'eq', ['is_historical', false])).toBe(true)
    expect(tx.ops.some(([op, args]) => op === 'lte' && args[0] === 'created_at')).toBe(true)
  })

  it('exclut les commandes historiques du calcul des soldes dus', async () => {
    await closeSingleSession('session-1', null, SESSION)
    const [orders] = callsTo(fake.calls, 'orders')
    expect(hasOp(orders, 'eq', ['organization_id', 'org-1'])).toBe(true)
    expect(hasOp(orders, 'eq', ['is_historical', false])).toBe(true)
  })
})

describe('closeSingleSession : e-mail de clôture', () => {
  let fake: ReturnType<typeof createSupabaseFake>

  beforeEach(() => {
    fake = managerProfiles()
    state.client = fake.client
    state.send = vi.fn(async () => ({ data: { id: 'email-1' }, error: null }))
  })

  it('envoie le nouveau rapport au destinataire résolu', async () => {
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result).toMatchObject({ success: true, emailSent: true, to: 'dev@test.local' })
    expect(state.send).toHaveBeenCalledTimes(1)
    const [payload] = (state.send as ReturnType<typeof vi.fn>).mock.calls[0] as [{ from: string; to: string[]; subject: string; html: string }]
    expect(payload.from).toBe("Pâtiss'App <onboarding@resend.dev>")
    expect(payload.to).toEqual(['dev@test.local'])
    expect(payload.subject).toMatch(/^📊 Rapport de journée — Pâtisserie Démo — /)
    expect(payload.html).toContain('Total encaiss')
    expect(payload.html).toContain('Détails de la caisse')
  })

  it("garde la session clôturée si l'envoi échoue", async () => {
    state.send = vi.fn(async () => { throw new Error('réseau') })
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result.success).toBe(true)
    expect(result.emailSent).toBe(false)
    const [update] = callsTo(fake.calls, 'sales_sessions')
    expect(hasOp(update, 'eq', ['status', 'open'])).toBe(true)
  })

  it("signale l'absence de destinataire sans échouer", async () => {
    fake = createSupabaseFake({ profiles: () => ({ data: null, error: null }) })
    state.client = fake.client
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result).toMatchObject({ success: true, emailSent: false, reason: 'No manager email found' })
    expect(state.send).not.toHaveBeenCalled()
  })
})

describe('closeSingleSession : correction pendant la clôture', () => {
  const sale = (method: string) => ({ amount: 1000, payment_method: 'cash', payment_details: { [method]: 1000 }, label_type: 'VENTE_DIRECTE' })
  const isTotalsRead = (ops: Array<[string, unknown[]]>) =>
    ops.some(([op, args]) => op === 'select' && args[0] === 'amount, payment_method, payment_details, label_type')

  function setup(counts: Array<number | null>, secondRead: FakeResult) {
    let countCall = 0
    let totalsRead = 0
    const fake = createSupabaseFake({
      profiles: call => (isSingle(call)
        ? { data: { id: 'manager-1', full_name: 'Koffi', role_slug: 'gerant' }, error: null }
        : { data: [], error: null }),
      vente_rapide_corrections: () => {
        const count = counts[countCall++]
        return count === null ? { data: null, error: { message: 'indisponible' } } : { data: null, error: null, count }
      },
      transactions: call => {
        if (!isTotalsRead(call.ops)) return { data: [], error: null }
        totalsRead += 1
        return totalsRead === 1 ? { data: [sale('Espèces')], error: null } : secondRead
      },
    })
    state.client = fake.client
    state.send = vi.fn(async () => ({ data: { id: 'email-1' }, error: null }))
    return { fake, reads: () => totalsRead }
  }

  const updates = (fake: ReturnType<typeof createSupabaseFake>) =>
    callsTo(fake.calls, 'sales_sessions')
      .flatMap(call => call.ops.filter(([op]) => op === 'update').map(([, args]) => args[0] as Record<string, unknown>))

  it('ne recalcule rien sans nouvelle correction', async () => {
    const { fake, reads } = setup([2, 2], { data: [], error: null })
    await closeSingleSession('session-1', null, SESSION)
    expect(reads()).toBe(1)
    expect(updates(fake)).toHaveLength(1)
  })

  it('fige les totaux corrigés', async () => {
    const { fake } = setup([0, 1], { data: [sale('Wave')], error: null })
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result).toMatchObject({ success: true, emailSent: true })
    const last = updates(fake).at(-1)
    expect(last).toMatchObject({ total_cash: 0, total_mobile_money: 1000 })
    expect(last?.metrics_snapshot).toMatchObject({ totalEspeces: 0, totalWave: 1000 })
  })

  it('garde les remboursements dans les totaux recalculés', async () => {
    const refund = { amount: -400, payment_method: 'cash', payment_details: { 'Espèces': -400 }, label_type: 'REMBOURSEMENT' }
    const { fake } = setup([0, 1], { data: [sale('Wave'), refund], error: null })
    await closeSingleSession('session-1', null, SESSION)
    const last = updates(fake).at(-1)
    expect(last).toMatchObject({ total_cash: -400, total_mobile_money: 1000 })
    expect(last?.metrics_snapshot).toMatchObject({ totalRevenue: 600, totalRemboursements: 400 })
  })

  it('recalcule par prudence si le comptage échoue', async () => {
    const { reads } = setup([null, 0], { data: [sale('Espèces')], error: null })
    await closeSingleSession('session-1', null, SESSION)
    expect(reads()).toBe(2)
  })

  it("n'envoie pas de rapport faux si le recalcul échoue", async () => {
    vi.spyOn(console, 'error').mockImplementationOnce(() => {})
    setup([0, 1], { data: null, error: { message: 'réseau' } })
    const result = await closeSingleSession('session-1', null, SESSION)
    expect(result).toMatchObject({ success: true, emailSent: false })
    expect(state.send).not.toHaveBeenCalled()
  })
})
