'use client'

import { useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { format } from 'date-fns'
import { RotateCcw, X, AlertTriangle, Search, Loader2 } from 'lucide-react'
import { getRefundableSales, rembourserTransaction } from '@/lib/actions/caisse'
import { PAYMENT_METHODS, type CanonicalPaymentMethod } from '@/lib/domain/payments'
import type { RefundableSale } from '@/lib/domain/refunds'

interface Props {
  onClose: () => void
  onSuccess: () => void
  currency: string
}

const labelStyle: React.CSSProperties = { display: 'block', fontWeight: 600, marginBottom: '6px', fontSize: '0.875rem' }
const touchStyle: React.CSSProperties = { minHeight: '48px', width: '100%' }

/** À monter seulement quand la fenêtre est ouverte : la saisie repart ainsi toujours de zéro. */
export default function RefundModal({ onClose, onSuccess, currency }: Props) {
  const [search, setSearch] = useState('')
  const [sales, setSales] = useState<RefundableSale[] | null>(null)
  const [selected, setSelected] = useState<RefundableSale | null>(null)
  const [amount, setAmount] = useState('')
  const [reason, setReason] = useState('')
  const [paymentMethod, setPaymentMethod] = useState<CanonicalPaymentMethod>('Espèces')
  const [submitting, setSubmitting] = useState(false)
  const [error, setError] = useState<string | null>(null)
  // Conservé si l'envoi échoue : une nouvelle tentative ne rembourse pas deux fois.
  const refundId = useRef<string>(crypto.randomUUID())

  const money = (value: number) => `${value.toLocaleString('fr-FR')} ${currency}`

  useEffect(() => {
    let cancelled = false
    const timer = window.setTimeout(async () => {
      try {
        const result = await getRefundableSales(search)
        if (cancelled) return
        if ('error' in result) {
          setSales([])
          setError(result.error)
        } else {
          setSales(result.sales)
          setError(null)
        }
      } catch {
        if (cancelled) return
        setSales([])
        setError('Connexion requise pour rembourser une vente.')
      }
    }, search ? 300 : 0)
    return () => {
      cancelled = true
      window.clearTimeout(timer)
    }
  }, [search])

  function selectSale(sale: RefundableSale) {
    refundId.current = crypto.randomUUID()
    setSelected(sale)
    setAmount(String(sale.remaining))
    setPaymentMethod(sale.defaultMethod)
    setError(null)
  }

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault()
    if (!selected || submitting) return

    const value = Number(amount)
    if (!Number.isFinite(value) || value <= 0) { setError('Montant invalide'); return }
    if (value > selected.remaining) { setError(`Le remboursement ne peut pas dépasser ${money(selected.remaining)}`); return }
    if (reason.trim().length < 3) { setError('Indiquez le motif (3 caractères minimum)'); return }

    setError(null)
    setSubmitting(true)
    try {
      const result = await rembourserTransaction({
        refundId: refundId.current,
        originalTransactionId: selected.id,
        amount: value,
        reason: reason.trim(),
        paymentMethod,
      })
      if (result.error) setError(result.error)
      else onSuccess()
    } catch {
      setError('Connexion perdue. Réessayez : le remboursement ne sera pas compté deux fois.')
    } finally {
      setSubmitting(false)
    }
  }

  return createPortal(
    <div
      role="dialog"
      aria-modal="true"
      aria-labelledby="refund-title"
      onKeyDown={e => { if (e.key === 'Escape' && !submitting) onClose() }}
      style={{ position: 'fixed', inset: 0, zIndex: 9999, display: 'flex', alignItems: 'center', justifyContent: 'center', padding: '16px', background: 'rgba(0,0,0,0.5)' }}
    >
      <div className="card" style={{ width: '100%', maxWidth: '520px', maxHeight: '90dvh', overflowY: 'auto', padding: '24px', background: 'white' }}>
        <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: '16px' }}>
          <h3 id="refund-title" style={{ display: 'flex', alignItems: 'center', gap: '10px', fontWeight: 800, fontSize: '1.05rem', margin: 0 }}>
            <RotateCcw size={20} color="var(--color-error)" /> Rembourser une vente
          </h3>
          <button type="button" onClick={onClose} disabled={submitting} aria-label="Fermer"
            style={{ width: 48, height: 48, display: 'grid', placeItems: 'center', background: 'none', border: 'none', cursor: 'pointer' }}>
            <X size={20} />
          </button>
        </div>

        {!selected ? (
          <>
            <label htmlFor="refund-search" style={labelStyle}>Client, référence ou numéro de commande</label>
            <div style={{ position: 'relative', marginBottom: '12px' }}>
              <Search size={18} color="var(--color-muted)" style={{ position: 'absolute', left: 12, top: 15 }} />
              <input id="refund-search" className="input" autoFocus value={search} onChange={e => setSearch(e.target.value)}
                style={{ ...touchStyle, paddingLeft: '40px' }} />
            </div>

            {sales === null ? (
              <p role="status" style={{ display: 'flex', alignItems: 'center', gap: '8px', color: 'var(--color-muted)', padding: '16px 0' }}>
                <Loader2 size={18} className="animate-spin" /> Chargement des ventes…
              </p>
            ) : sales.length === 0 ? (
              !error && <p style={{ color: 'var(--color-muted)', padding: '16px 0' }}>
                Aucune vente remboursable. Une commande en cours doit d&apos;abord être livrée ou annulée.
              </p>
            ) : (
              <ul style={{ listStyle: 'none', margin: 0, padding: 0, display: 'flex', flexDirection: 'column', gap: '8px', maxHeight: '50dvh', overflowY: 'auto' }}>
                {sales.map(sale => (
                  <li key={sale.id}>
                    <button type="button" onClick={() => selectSale(sale)}
                      style={{ ...touchStyle, display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: '12px', padding: '10px 14px', textAlign: 'left', background: 'white', border: '1px solid var(--color-caisse-border)', borderRadius: '10px', cursor: 'pointer' }}>
                      <span style={{ minWidth: 0 }}>
                        <span style={{ display: 'block', fontWeight: 700, overflowWrap: 'anywhere' }}>{sale.clientName}</span>
                        <span style={{ fontSize: '0.78rem', color: 'var(--color-muted)' }}>
                          {sale.createdAt ? format(new Date(sale.createdAt), 'dd/MM/yyyy HH:mm') : ''} · #{sale.reference}
                        </span>
                      </span>
                      <span style={{ textAlign: 'right', flexShrink: 0 }}>
                        <span style={{ display: 'block', fontWeight: 700 }}>{money(sale.amount)}</span>
                        {sale.refunded > 0 && (
                          <span style={{ fontSize: '0.78rem', color: 'var(--color-error)' }}>Reste {money(sale.remaining)}</span>
                        )}
                      </span>
                    </button>
                  </li>
                ))}
              </ul>
            )}
          </>
        ) : (
          <form onSubmit={handleSubmit} noValidate style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
            <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: '12px', padding: '10px 14px', borderRadius: '10px', background: 'var(--color-well)' }}>
              <div style={{ minWidth: 0 }}>
                <div style={{ fontWeight: 700, overflowWrap: 'anywhere' }}>{selected.clientName} · #{selected.reference}</div>
                <div style={{ fontSize: '0.8rem', color: 'var(--color-muted)' }}>
                  Encaissé {money(selected.amount)}{selected.refunded > 0 && ` · déjà remboursé ${money(selected.refunded)}`}
                </div>
              </div>
              <button type="button" className="btn-secondary" disabled={submitting} onClick={() => { setSelected(null); setError(null) }} style={{ minHeight: '48px', flexShrink: 0 }}>
                Changer
              </button>
            </div>

            <div>
              <label htmlFor="refund-amount" style={labelStyle}>
                Montant à rembourser <span style={{ color: 'var(--color-muted)', fontWeight: 400 }}>(maximum {money(selected.remaining)})</span>
              </label>
              <input id="refund-amount" type="number" inputMode="numeric" min="1" max={selected.remaining} step="any" className="input"
                value={amount} onChange={e => setAmount(e.target.value)} style={touchStyle} />
            </div>

            <div>
              <label htmlFor="refund-method" style={labelStyle}>Argent rendu par</label>
              <select id="refund-method" className="input" value={paymentMethod} style={touchStyle}
                onChange={e => setPaymentMethod(e.target.value as CanonicalPaymentMethod)}>
                {PAYMENT_METHODS.map(method => <option key={method}>{method}</option>)}
              </select>
            </div>

            <div>
              <label htmlFor="refund-reason" style={labelStyle}>Motif</label>
              <textarea id="refund-reason" className="input" rows={2} maxLength={500} value={reason}
                onChange={e => setReason(e.target.value)} placeholder="Ex. : produit abîmé" style={{ width: '100%', resize: 'vertical' }} />
            </div>

            <p style={{ margin: 0, fontSize: '0.8rem', color: 'var(--color-muted)' }}>
              Le montant est déduit de la caisse ouverte. Le stock ne change pas.
            </p>

            <button type="submit" disabled={submitting}
              style={{ minHeight: '48px', flexShrink: 0, border: 'none', borderRadius: '999px', fontWeight: 700, cursor: 'pointer', background: 'var(--color-error)', color: 'white', opacity: submitting ? 0.6 : 1 }}>
              {submitting ? 'Enregistrement…' : 'Enregistrer le remboursement'}
            </button>
          </form>
        )}

        {error && (
          <div role="alert" style={{ display: 'flex', gap: '8px', alignItems: 'flex-start', marginTop: '16px', background: 'rgba(217,79,56,0.08)', border: '1px solid rgba(217,79,56,0.3)', borderRadius: '8px', padding: '10px 14px', color: 'var(--color-error)', fontSize: '0.875rem' }}>
            <AlertTriangle size={16} style={{ flexShrink: 0, marginTop: '1px' }} /> {error}
          </div>
        )}
      </div>
    </div>,
    document.body
  )
}
