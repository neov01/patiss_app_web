'use client'

import { useState } from 'react'
import { ArrowRight } from 'lucide-react'
import { toast } from 'sonner'
import { getVenteRapideCorrections, type VenteRapideCorrectionEntry } from '@/lib/actions/vente-rapide-corrections'
import { describeCorrection } from '@/lib/domain/vente-rapide-correction'

const PAGE_SIZE = 30

export default function VenteRapideCorrectionsList({ initialEntries, initialCount, initialHasMore, currency }: {
  initialEntries: VenteRapideCorrectionEntry[]
  initialCount: number
  initialHasMore: boolean
  currency: string
}) {
  const [entries, setEntries] = useState(initialEntries)
  const [page, setPage] = useState(1)
  const [hasMore, setHasMore] = useState(initialHasMore)
  const [loading, setLoading] = useState(false)

  const loadMore = async () => {
    setLoading(true)
    try {
      const result = await getVenteRapideCorrections({ page: page + 1, pageSize: PAGE_SIZE })
      if ('error' in result) {
        toast.error(result.error)
        return
      }
      setEntries(prev => {
        const known = new Set(prev.map(entry => entry.id))
        return [...prev, ...result.entries.filter(entry => !known.has(entry.id))]
      })
      setHasMore(result.hasMore)
      setPage(page + 1)
    } catch {
      toast.error("L'historique des corrections est indisponible.")
    } finally {
      setLoading(false)
    }
  }

  return (
    <div style={{ maxWidth: 960, margin: '0 auto', padding: '24px 16px 80px' }}>
      <h1 style={{ fontSize: '1.5rem', fontWeight: 800, marginBottom: 4 }}>Corrections des ventes rapides</h1>
      <p style={{ color: 'var(--color-muted)', marginBottom: 24 }}>
        {initialCount} correction{initialCount > 1 ? 's' : ''} enregistrée{initialCount > 1 ? 's' : ''}
      </p>
      <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
        {entries.map(entry => (
          <article key={entry.id} style={{ border: '1.5px solid var(--color-border)', borderRadius: 16, padding: 16, background: 'var(--color-lift)' }}>
            <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap', alignItems: 'center' }}>
              <strong>{entry.reference_code}</strong>
              <span style={{ color: 'var(--color-muted)', fontSize: '0.85rem' }}>
                par {entry.corrected_by_name} · {new Date(entry.created_at).toLocaleString('fr-FR')}
              </span>
            </div>
            <ul style={{ listStyle: 'none', padding: 0, margin: '10px 0' }}>
              {describeCorrection(entry.before_snapshot, entry.after_snapshot, currency).map(change => (
                <li key={change.label} style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: 6, fontSize: '0.9rem' }}>
                  <strong>{change.label} :</strong> {change.before} <ArrowRight size={14} aria-label="devient" /> {change.after}
                </li>
              ))}
            </ul>
            <p style={{ margin: 0, fontSize: '0.9rem' }}>Motif : {entry.reason}</p>
          </article>
        ))}
        {entries.length === 0 && (
          <p style={{ textAlign: 'center', color: 'var(--color-muted)', padding: '40px 0' }}>Aucune correction enregistrée.</p>
        )}
      </div>
      {hasMore && (
        <button type="button" onClick={loadMore} disabled={loading} style={{ display: 'block', minHeight: 48, margin: '24px auto 0', padding: '0 24px', borderRadius: 999, border: '1.5px solid var(--color-border)', background: 'var(--color-lift)', fontWeight: 700, cursor: 'pointer' }}>
          {loading ? 'Chargement…' : 'Charger plus'}
        </button>
      )}
    </div>
  )
}
