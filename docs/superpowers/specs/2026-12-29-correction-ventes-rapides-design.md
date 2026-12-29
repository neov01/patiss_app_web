# Correction des ventes rapides — Design

Date : 2026-12-29
Statut : conception validée par l'utilisateur, spec et maquette en attente de relecture

## Contexte

Une vente rapide (`transactions` avec `label_type = 'VENTE_DIRECTE'` et `order_id IS NULL`) ne peut pas être corrigée. Le gérant peut seulement la supprimer, le vendeur ne peut rien faire. Cas réel : la vente 725A82D8, payée par Wave, avait été enregistrée en espèces. Elle a été corrigée à la main en base le 2026-12-29.

Objectif : corriger le moyen de paiement, les produits et les quantités depuis Commandes > Ventes Rapides, sans fausser la caisse, le stock ou la fidélité, et en gardant une trace.

## Règles métier

1. Rôles autorisés : `vendeur`, `gerant`, `super_admin`, dans leur propre organisation.
2. Une vente n'est corrigeable que pendant la session de caisse où elle a été faite, même pour le gérant : la session est ouverte et `transactions.created_at >= sales_sessions.opened_at`.
3. Sont exclues : les ventes historiques (`is_historical`), supprimées (`deleted_at`), liées à une commande, et les remboursements.
4. Le motif est obligatoire : 3 à 500 caractères après suppression des espaces aux extrémités.
5. La référence, l'heure, le client et le vendeur d'origine ne changent pas.
6. Une correction sans aucun changement est refusée.

## Approches envisagées

1. **Supprimer puis ressaisir** : écartée. La référence et l'heure changent, et la correction ne laisse pas de trace.
2. **Annulation comptable et nouvelle vente** : écartée. Trois lignes pour une erreur de saisie alourdissent la liste et les rapports.
3. **Retenue** : modification en place par une RPC atomique, avec une table d'historique dédiée.

## Modèle de données

### `transactions`

Ajout de `corrected_at timestamptz null`. La colonne sert à afficher la mention « Corrigée » et à détecter deux corrections simultanées.

### Nouvelle table `vente_rapide_corrections`

| Colonne | Type | Notes |
|---|---|---|
| `id` | uuid pk | |
| `organization_id` | uuid not null | FK `organizations`, cloisonnement RLS |
| `transaction_id` | uuid not null | sans FK : l'historique survit à la suppression de la vente |
| `reference_code` | text not null | référence figée |
| `session_id` | uuid not null | session de caisse de la correction |
| `corrected_by` | uuid null | FK `profiles`, `ON DELETE SET NULL` |
| `corrected_by_name` | text not null | nom figé |
| `reason` | text not null | motif |
| `before_snapshot` | jsonb not null | montant, paiement, répartition, lignes |
| `after_snapshot` | jsonb not null | même format |
| `created_at` | timestamptz not null | `now()` |

Index : `(organization_id, created_at DESC)` et `(session_id)`.

RLS : lecture pour le `gerant` de l'organisation et le `super_admin`. Aucune policy d'écriture : seule la RPC écrit dans la table.

La table `audit_logs` prévue par la migration `20260517000003` n'existe pas en production. Ce chantier ne s'appuie donc pas dessus.

## RPC `corriger_vente_rapide_atomic`

Paramètres : `p_transaction_id`, `p_expected_corrected_at`, `p_payment_details`, `p_payment_method`, `p_items`, `p_reason`.

Chaque élément de `p_items` contient soit `item_id` (ligne conservée), soit `product_id` (produit ajouté), avec une `quantity` entière supérieure à 0. Aucun prix, total ou identifiant d'organisation n'est accepté du client.

La fonction est `SECURITY DEFINER`, avec `search_path = public`. L'exécution est retirée à `PUBLIC` et `anon`, et accordée à `authenticated`. L'acteur est toujours `auth.uid()`.

Déroulé, dans une seule transaction SQL :

1. Vérifier l'acteur : profil actif, rôle et organisation.
2. Verrouiller la session ouverte de l'organisation avec `FOR SHARE`. Refuser s'il n'y en a pas.
3. Verrouiller la vente avec `FOR UPDATE` et vérifier les règles 2 et 3.
4. Comparer `corrected_at` à `p_expected_corrected_at` avec `IS DISTINCT FROM`. En cas d'écart, refuser et demander de recharger.
5. Vérifier les lignes : au moins une ; chaque `item_id` appartient à la vente et n'apparaît qu'une fois ; chaque produit ajouté est actif et appartient à l'organisation.
6. Fixer les prix : une ligne conservée garde son `unit_price` ; un produit ajouté prend `products.selling_price`.
7. Calculer le total. La répartition des paiements, sans montant négatif ni moyen inconnu, doit lui être exactement égale. Si le total vaut 0, la répartition est vide et `p_payment_method` est conservé.
8. Calculer l'écart net de stock par produit, puis verrouiller les produits par ordre d'`id` pour éviter les interblocages. Diminuer via `decrement_product_stock`, ou réaugmenter si `track_stock` est actif.
9. Mettre à jour les lignes, le montant, `payment_details`, `payment_method` et `corrected_at`. `payment_method` passe par `normalize_payment_method`, comme à l'encaissement. Un paiement mixte y est donc stocké `cash` : la fenêtre, le résumé et l'historique lisent `payment_details`, qui fait foi.
10. Si un client est rattaché, appliquer l'écart `floor(nouveau / 1000) - floor(ancien / 1000)` aux points, sans descendre sous 0.
11. Écrire l'historique.

Toute erreur annule l'ensemble.

## Clôture de caisse

`closeSingleSession` lit les ventes, puis ferme la session dans une requête séparée. Une correction validée entre les deux fausserait les totaux figés.

Après le passage à `closed`, la clôture vérifie donc s'il existe une correction pour cette session depuis la lecture des ventes. Si oui, elle relit les ventes, recalcule les métriques, met à jour `total_cash`, `total_mobile_money` et `metrics_snapshot`, puis envoie le rapport avec ces chiffres.

Le verrou `FOR SHARE` garantit que la fermeture attend une correction en cours. Une fois la session fermée, la RPC refuse toute correction. Si ce recalcul échoue, la session reste fermée, l'erreur est journalisée sans donnée sensible et le rapport n'est pas envoyé avec des chiffres faux.

## Actions serveur

- `corrigerVenteRapide(input)` : validation Zod, `ensureActiveSubscription`, `requireRoleContext`, `requireOpenSalesSession`, appel de la RPC, puis revalidation de `/commandes`, `/caisse`, `/dashboard` et `/catalogue`.
- `getVenteRapideCorrections({ page, pageSize })` : lecture paginée réservée à `gerant` et `super_admin`.

Ces actions vont dans un nouveau fichier `src/lib/actions/vente-rapide-corrections.ts`, car `orders.ts` est déjà très long.

## Interface

### Liste des ventes rapides

- Un bouton crayon « Modifier la vente » s'affiche sur les ventes corrigeables, en version mobile et bureau. Il est masqué en mode consultation. La zone tactile fait 48 px.
- La page transmet `opened_at` de la session ouverte pour savoir quelles ventes sont corrigeables. La base reste seule juge.
- Une vente corrigée porte la mention « Corrigée ».

### Fenêtre « Modifier la vente »

Nouveau composant `EditVitrineSaleModal.tsx` :

- lignes avec quantité, suppression et ajout d'un produit ;
- moyen de paiement parmi Espèces, Orange Money, Wave, MTN MOMO et Moov Money, ou paiement mixte avec un montant par moyen ;
- motif ;
- résumé avant/après, avec le montant à encaisser ou à rendre au client ;
- bouton « Enregistrer la correction ».

L'application n'encaisse ni ne rend l'argent : elle indique l'écart, et le vendeur le règle avec le client.

Hors connexion, la correction est refusée avec un message. Elle n'entre pas dans la file de synchronisation.

### Historique

La page `/commandes/audit` reçoit deux onglets : « Suppressions » (contenu actuel) et « Corrections ». Le second n'apparaît que pour le gérant et le `super_admin`. Chaque entrée montre la référence, l'auteur, la date, le motif et les différences avant/après.

## Messages d'erreur

| Cas | Message |
|---|---|
| Caisse de la vente clôturée | « La caisse de cette vente est clôturée. Elle ne peut plus être corrigée. » |
| Vente déjà corrigée entre-temps | « Cette vente vient d'être modifiée. Rechargez la page. » |
| Stock insuffisant | « Stock insuffisant pour [produit] (disponible : N). » |
| Répartition incorrecte | « La répartition des paiements doit être égale au total. » |
| Hors connexion | « Connexion requise pour corriger une vente. » |

Dans tous ces cas, la vente reste inchangée et la saisie est conservée.

## Tests

SQL, sur le projet Supabase de test, jamais en production :

- paiement seul : montant et stock inchangés ;
- paiement mixte : répartition exacte, stockage identique à un encaissement mixte ;
- changement de produit, de quantité, produit ajouté ou retiré, produit sans suivi de stock ;
- stock insuffisant : aucune écriture ;
- vente faite avant l'ouverture de la session, session fermée, vente historique, liée ou supprimée : refus ;
- autre organisation, rôle non autorisé, profil inactif, `anon` : refus ;
- deux corrections simultanées : une seule passe ;
- correction simultanée à la clôture : totaux figés exacts ;
- vendeur qui lit l'historique, écriture directe dans la table : refus ;
- points de fidélité en hausse et en baisse.

TypeScript : validation des entrées, actions serveur, recalcul à la clôture, résumé avant/après.

Écran : parcours vendeur et gérant, en mobile et en bureau.

## Mise en production

1. Migration rejouée et testée sur le projet de test.
2. Migration appliquée en production après accord explicite de l'utilisateur.
3. Déploiement du code ensuite, car il dépend de la nouvelle colonne et de la RPC.

## Hors périmètre

- Correction après clôture.
- Correction hors connexion.
- Modification du client, de la date ou d'un prix unitaire.
- **Suppression d'une ancienne vente** : `deleteVitrineSale` exige qu'une caisse soit ouverte, mais pas celle de la vente. Un gérant peut donc encore supprimer une vente d'une session clôturée. À décider séparément.
- **Remboursements** : un remboursement n'est pas relié à sa vente d'origine en base. La correction ne peut donc pas détecter qu'une vente a déjà été remboursée.
