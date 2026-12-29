// src/lib/actions/expenses.test.ts
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { callsTo, createSupabaseFake, hasOp, isSingle, type FakeHandler } from '@/test/supabase-fake'

const state = vi.hoisted(() => ({ client: null as unknown }))

vi.mock('next/cache', () => ({ revalidatePath: () => {} }))
vi.mock('@/lib/auth/organization-context', () => ({
  AuthContextError: class extends Error {},
  requireOrgRole: async () => ({ supabase: state.client, organizationId: 'org-1', userId: 'user-1' }),
}))

import { getActiveExpenseCycleData, getWeeklyBilanPreviewAction } from './expenses'

const CYCLE = {
  id: 'cycle-1',
  start_date: '2026-12-21T00:00:00.000Z',
  end_date: '2026-12-27T23:59:59.999Z',
  current_balance: 70000,
}

function setup(outflows: FakeHandler) {
  const fake = createSupabaseFake({
    organizations: () => ({ data: { weekly_expense_budget: 150000 }, error: null }),
    sales_sessions: () => ({ data: { id: 's1', opened_at: '2026-12-27T07:00:00.000Z' }, error: null }),
    expense_cycles: call => ({ data: isSingle(call) ? null : [], error: null }),
    transactions: () => ({
      data: [
        { amount: 60000, payment_method: 'cash', payment_details: { cash: 60000 } },
        { amount: 40000, payment_method: 'cash', payment_details: {} },
      ],
      error: null,
    }),
    cash_outflows: outflows,
  })
  state.client = { ...fake.client, rpc: async () => ({ data: CYCLE, error: null }) }
  return fake
}

describe('espèces du tiroir de la régie', () => {
  let fake: ReturnType<typeof setup>
  beforeEach(() => {
    fake = setup(() => ({ data: [{ amount: 15000 }], error: null }))
  })

  it('déduit les sorties de la session des espèces disponibles, pas des recettes', async () => {
    const result = await getActiveExpenseCycleData()
    expect(result).toMatchObject({ success: true, availableCashInDrawer: 85000, totalWeekCashSales: 100000 })
    const [outflows] = callsTo(fake.calls, 'cash_outflows')
    expect(hasOp(outflows, 'eq', ['organization_id', 'org-1'])).toBe(true)
    expect(hasOp(outflows, 'eq', ['sales_session_id', 's1'])).toBe(true)
  })

  it('déduit les sorties de la semaine du bilan', async () => {
    const result = await getWeeklyBilanPreviewAction()
    expect(result.preview).toMatchObject({ netWeekCash: 85000, recharge: 80000, toRemit: 5000 })
    const [outflows] = callsTo(fake.calls, 'cash_outflows')
    expect(hasOp(outflows, 'eq', ['organization_id', 'org-1'])).toBe(true)
    expect(hasOp(outflows, 'gte', ['created_at', CYCLE.start_date])).toBe(true)
  })

  it('ignore les imports historiques', async () => {
    await getActiveExpenseCycleData()
    await getWeeklyBilanPreviewAction()
    const calls = callsTo(fake.calls, 'transactions')
    expect(calls).toHaveLength(3)
    for (const call of calls) expect(hasOp(call, 'eq', ['is_historical', false])).toBe(true)
  })

  it('sorties illisibles : aucune espèce annoncée disponible, bilan refusé', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {})
    setup(() => ({ data: null, error: { message: 'lecture impossible' } }))
    expect(await getActiveExpenseCycleData()).toMatchObject({ success: true, availableCashInDrawer: 0 })
    expect((await getWeeklyBilanPreviewAction()).success).toBe(false)
  })
})
