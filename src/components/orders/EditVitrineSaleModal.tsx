'use client'

import { useState, type CSSProperties } from 'react'
import { createPortal } from 'react-dom'
import { ArrowRight, Loader2, Minus, Plus, Trash2, X } from 'lucide-react'
import { toast } from 'sonner'
import { corrigerVenteRapide } from '@/lib/actions/vente-rapide-corrections'
import { PAYMENT_METHODS, type CanonicalPaymentMethod, type PaymentDetails } from '@/lib/domain/payments'
import {
  CORRECTION_REASON_MAX,
  describeCorrection,
  isMixedPayment,
  isValidCorrectionReason,
  primaryPaymentMethod,
  readSalePayment,
  type VenteRapideSnapshot,
} from '@/lib/domain/vente-rapide-correction'
import type { VitrineSaleTransaction } from './OrdersClient'

type Product = { id: string; name: string; selling_price: number; current_stock: number | null }
type Line = { key: string; itemId: string | null; productId: string | null; name: string; unitPrice: number; quantity: number }

interface Props {
  sale: VitrineSaleTransaction
  products: Product[]
  currency: string
  onClose: () => void
  onSaved: () => void
}

const control: CSSProperties = {
  minHeight: 48, borderRadius: 12, border: '1.5px solid var(--color-border)',
  background: 'var(--color-lift)', color: 'var(--color-text)', fontWeight: 700, cursor: 'pointer',
}
const iconButton: CSSProperties = { ...control, width: 48, display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 0 }
const label: CSSProperties = { display: 'block', fontWeight: 700, fontSize: '0.85rem', marginBottom: 8 }

export default function EditVitrineSaleModal({ sale, products, currency, onClose, onSaved }: Props) {
  const initialPayment = readSalePayment(sale)
  const [lines, setLines] = useState<Line[]>(() => (sale.transaction_items ?? []).map(item => ({
    key: item.id,
    itemId: item.id,
    productId: item.product_id,
    name: item.name ?? 'Article',
    unitPrice: Number(item.unit_price) || 0,
    quantity: Number(item.quantity) || 1,
  })))
  const [method, setMethod] = useState<CanonicalPaymentMethod | 'MIXTE'>(
    () => (isMixedPayment(sale) ? 'MIXTE' : primaryPaymentMethod(sale))
  )
  const [mixed, setMixed] = useState<Record<string, string>>(() => Object.fromEntries(
    PAYMENT_METHODS.map(m => [m, initialPayment[m] > 0 ? String(initialPayment[m]) : ''])
  ))
  const [reason, setReason] = useState('')
  const [error, setError] = useState('')
  const [saving, setSaving] = useState(false)

  const total = lines.reduce((sum, line) => sum + line.quantity * line.unitPrice, 0)
  const details: PaymentDetails = {}
  if (method === 'MIXTE') {
    for (const m of PAYMENT_METHODS) {
      const value = Number(mixed[m]) || 0
      if (value > 0) details[m] = value
    }
  } else if (total > 0) {
    details[method] = total
  }
  const paid = Object.values(details).reduce<number>((sum, value) => sum + (value ?? 0), 0)
  const fallbackMethod = method === 'MIXTE' ? primaryPaymentMethod(sale) : method

  const before: VenteRapideSnapshot = {
    amount: Number(sale.amount) || 0,
    payment_method: sale.payment_method ?? 'cash',
    payment_details: initialPayment,
    items: (sale.transaction_items ?? []).map(item => ({
      item_id: item.id, product_id: item.product_id, name: item.name ?? 'Article',
      quantity: Number(item.quantity) || 0, unit_price: Number(item.unit_price) || 0,
    })),
  }
  const after: VenteRapideSnapshot = {
    amount: total,
    payment_method: fallbackMethod,
    // À total nul, la répartition est vide : on affiche le moyen choisi.
    payment_details: details,
    items: lines.map(line => ({
      item_id: line.itemId, product_id: line.productId, name: line.name,
      quantity: line.quantity, unit_price: line.unitPrice,
    })),
  }
  const changes = describeCorrection(before, after, currency)
  const difference = total - before.amount
  const money = (value: number) => `${value.toLocaleString('fr-FR')} ${currency}`

  const setQuantity = (key: string, quantity: number) => {
    setError('')
    setLines(prev => prev.map(line => (line.key === key ? { ...line, quantity: Math.min(9999, Math.max(1, quantity)) } : line)))
  }

  const addProduct = (productId: string) => {
    const product = products.find(p => p.id === productId)
    if (!product) return
    setError('')
    setLines(prev => {
      const added = prev.find(line => !line.itemId && line.productId === productId)
      if (added) return prev.map(line => (line === added ? { ...line, quantity: Math.min(9999, line.quantity + 1) } : line))
      return [...prev, {
        key: `nouveau-${productId}`, itemId: null, productId, name: product.name,
        unitPrice: Number(product.selling_price) || 0, quantity: 1,
      }]
    })
  }

  const handleSave = async () => {
    if (lines.length === 0) return setError('La vente doit contenir au moins un produit.')
    if (paid !== total) return setError('La répartition des paiements doit être égale au total.')
    if (changes.length === 0) return setError('Aucun changement à enregistrer.')
    if (!isValidCorrectionReason(reason)) return setError('Indiquez un motif de 3 à 500 caractères.')
    if (!navigator.onLine) return setError('Connexion requise pour corriger une vente.')

    setSaving(true)
    setError('')
    try {
      const result = await corrigerVenteRapide({
        transactionId: sale.id,
        expectedCorrectedAt: sale.corrected_at ?? null,
        paymentMethod: fallbackMethod,
        paymentDetails: details,
        items: lines.map(line => (line.itemId
          ? { item_id: line.itemId, quantity: line.quantity }
          : { product_id: line.productId, quantity: line.quantity })),
        reason,
      })
      if ('error' in result) {
        setError(result.error)
        return
      }
      toast.success('Vente corrigée')
      onSaved()
    } catch {
      setError("La réponse n'est pas arrivée. Rechargez la page pour vérifier la vente avant de réessayer.")
    } finally {
      setSaving(false)
    }
  }

  // Portail : dans la page, la barre mobile passerait par-dessus les boutons.
  return createPortal(
    <div style={{ position: 'fixed', inset: 0, zIndex: 100, display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 16 }}>
      <div style={{ position: 'absolute', inset: 0, background: 'rgba(45,27,14,0.6)' }} onClick={saving ? undefined : onClose} />
      <div
        role="dialog"
        aria-modal="true"
        aria-labelledby="edit-vitrine-title"
        onKeyDown={event => { if (event.key === 'Escape' && !saving) onClose() }}
        style={{ position: 'relative', width: '100%', maxWidth: 560, maxHeight: '90vh', overflowY: 'auto', background: 'var(--color-lift)', borderRadius: 24, padding: 24, boxShadow: 'var(--shadow-lg)' }}
      >
        <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 12, marginBottom: 20 }}>
          <div>
            <h3 id="edit-vitrine-title" style={{ margin: 0, fontSize: '1.2rem', fontWeight: 800 }}>
              Modifier la vente {sale.id.substring(0, 8).toUpperCase()}
            </h3>
            <p style={{ margin: '4px 0 0', color: 'var(--color-muted)', fontSize: '0.85rem' }}>
              {sale.created_at ? new Date(sale.created_at).toLocaleString('fr-FR', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) : '—'}
              {sale.creator_profile ? ` · ${sale.creator_profile.full_name}` : ''}
            </p>
          </div>
          <button type="button" autoFocus onClick={onClose} disabled={saving} aria-label="Fermer" style={iconButton}><X size={20} /></button>
        </div>

        <span style={label}>Produits</span>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
          {lines.map(line => (
            <div key={line.key} style={{ display: 'flex', alignItems: 'center', gap: 8, flexWrap: 'wrap', background: 'var(--color-well)', borderRadius: 12, padding: 10 }}>
              <div style={{ flex: '1 1 160px' }}>
                <div style={{ fontWeight: 700 }}>{line.name}</div>
                <div style={{ fontSize: '0.8rem', color: 'var(--color-muted)' }}>{money(line.unitPrice)}</div>
              </div>
              <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                <button type="button" aria-label={`Diminuer la quantité de ${line.name}`} disabled={line.quantity <= 1} onClick={() => setQuantity(line.key, line.quantity - 1)} style={{ ...iconButton, opacity: line.quantity <= 1 ? 0.5 : 1 }}><Minus size={18} /></button>
                <span aria-live="polite" style={{ minWidth: 28, textAlign: 'center', fontWeight: 800 }}>{line.quantity}</span>
                <button type="button" aria-label={`Augmenter la quantité de ${line.name}`} onClick={() => setQuantity(line.key, line.quantity + 1)} style={iconButton}><Plus size={18} /></button>
                <button type="button" aria-label={`Retirer ${line.name}`} onClick={() => { setError(''); setLines(prev => prev.filter(l => l.key !== line.key)) }} style={{ ...iconButton, color: 'var(--color-error)' }}><Trash2 size={18} /></button>
              </div>
            </div>
          ))}
        </div>
        <select aria-label="Ajouter un produit" value="" onChange={event => addProduct(event.target.value)} style={{ ...control, width: '100%', padding: '0 12px', marginTop: 8 }}>
          <option value="">+ Ajouter un produit</option>
          {products.map(product => (
            <option key={product.id} value={product.id}>{product.name} — {money(Number(product.selling_price) || 0)}</option>
          ))}
        </select>

        <span style={{ ...label, marginTop: 20 }}>Moyen de paiement</span>
        <div role="group" aria-label="Moyen de paiement" style={{ display: 'flex', flexWrap: 'wrap', gap: 8 }}>
          {[...PAYMENT_METHODS, 'MIXTE' as const].map(option => (
            <button
              key={option}
              type="button"
              aria-pressed={method === option}
              onClick={() => { setError(''); setMethod(option) }}
              style={{ ...control, padding: '0 14px', ...(method === option ? { background: 'var(--color-secondary)', border: '1.5px solid var(--color-secondary)', color: 'white' } : {}) }}
            >
              {option === 'MIXTE' ? 'Mixte' : option}
            </button>
          ))}
        </div>
        {method === 'MIXTE' && (
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(150px, 1fr))', gap: 8, marginTop: 12 }}>
            {PAYMENT_METHODS.map(m => (
              <label key={m} style={{ fontSize: '0.8rem', fontWeight: 700 }}>
                {m}
                <input
                  type="number" inputMode="decimal" min={0} value={mixed[m]}
                  onChange={event => { setError(''); setMixed(prev => ({ ...prev, [m]: event.target.value })) }}
                  style={{ ...control, width: '100%', padding: '0 12px', boxSizing: 'border-box', cursor: 'text' }}
                />
              </label>
            ))}
            <p style={{ gridColumn: '1 / -1', margin: 0, fontSize: '0.85rem', color: paid === total ? 'var(--color-success)' : 'var(--color-error)' }}>
              Réparti : {money(paid)} sur {money(total)}
            </p>
          </div>
        )}

        <label htmlFor="edit-vitrine-reason" style={{ ...label, marginTop: 20 }}>Motif (obligatoire)</label>
        <textarea
          id="edit-vitrine-reason" value={reason} maxLength={CORRECTION_REASON_MAX} rows={2}
          aria-describedby="edit-vitrine-error"
          placeholder="Ex. : le client a payé par Wave"
          onChange={event => { setError(''); setReason(event.target.value) }}
          style={{ ...control, width: '100%', padding: 12, boxSizing: 'border-box', fontWeight: 400, cursor: 'text', resize: 'vertical' }}
        />

        <div aria-live="polite" style={{ background: 'var(--color-well)', borderRadius: 12, padding: 14, marginTop: 16, fontSize: '0.9rem' }}>
          {changes.length === 0 ? 'Aucun changement pour le moment.' : changes.map(change => (
            <div key={change.label} style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: 6 }}>
              <strong>{change.label} :</strong> {change.before || '—'} <ArrowRight size={14} aria-label="devient" /> {change.after || '—'}
            </div>
          ))}
          {difference !== 0 && (
            <div style={{ marginTop: 8, fontWeight: 800 }}>
              {difference > 0 ? `À encaisser : ${money(difference)}` : `À rendre au client : ${money(-difference)}`}
            </div>
          )}
        </div>

        <p id="edit-vitrine-error" role="alert" style={{ minHeight: 22, margin: '12px 0', color: 'var(--color-error)', fontWeight: 700, fontSize: '0.85rem' }}>{error}</p>

        <div style={{ display: 'flex', gap: 12, flexWrap: 'wrap' }}>
          <button type="button" onClick={onClose} disabled={saving} style={{ ...control, flex: '1 1 140px' }}>Annuler</button>
          <button type="button" onClick={handleSave} disabled={saving} style={{ ...control, flex: '2 1 220px', display: 'flex', alignItems: 'center', justifyContent: 'center', gap: 8, background: 'var(--color-primary)', border: '1.5px solid var(--color-primary)', color: 'white' }}>
            {saving && <Loader2 size={18} className="animate-spin" aria-hidden="true" />}
            {saving ? 'Enregistrement…' : 'Enregistrer la correction'}
          </button>
        </div>
      </div>
    </div>,
    document.body
  )
}
