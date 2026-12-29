'use client'

import { useState, type ReactNode } from 'react'

export default function AuditTabs({ deletions, corrections }: { deletions: ReactNode; corrections: ReactNode }) {
  const [tab, setTab] = useState<'deletions' | 'corrections'>('deletions')
  const options = [
    { id: 'deletions' as const, label: 'Suppressions' },
    { id: 'corrections' as const, label: 'Corrections' },
  ]

  return (
    <>
      <div role="group" aria-label="Type d'historique" style={{ display: 'flex', gap: 8, maxWidth: 960, margin: '0 auto', padding: '24px 16px 0' }}>
        {options.map(option => {
          const active = tab === option.id
          return (
            <button key={option.id} type="button" aria-pressed={active} onClick={() => setTab(option.id)}
              style={{
                minHeight: 48, padding: '0 20px', borderRadius: 999, fontWeight: 700, cursor: 'pointer',
                border: '1.5px solid var(--color-border)',
                background: active ? 'var(--color-secondary)' : 'var(--color-lift)',
                color: active ? 'white' : 'var(--color-text)',
              }}>
              {option.label}
            </button>
          )
        })}
      </div>
      <div hidden={tab !== 'deletions'}>{deletions}</div>
      <div hidden={tab !== 'corrections'}>{corrections}</div>
    </>
  )
}
