# Remboursements de caisse — Design

Date : 2026-12-29
Statut : validé par l'utilisateur. Migration appliquée en production le 2026-12-29, code en attente de fusion.

## Problème

- La contrainte `transactions_label_type_check` refusait `REMBOURSEMENT` : aucun remboursement ne pouvait être enregistré, et aucun écran ne donnait accès à la fonction.
- `payment_details` était positif alors que `amount` était négatif : un remboursement aurait augmenté les totaux de caisse.
- Rien ne limitait les remboursements répétés, ne reliait le remboursement à sa vente, ni n'enregistrait le motif.

## Règles

1. Rôles : `gerant` et `super_admin`, dans leur pâtisserie, caisse ouverte.
2. Le remboursement compte dans la caisse du jour où l'argent est rendu. Les clôtures passées ne changent pas.
3. La somme des remboursements ne dépasse jamais la vente.
4. Le moyen d'origine est proposé et reste modifiable. Pour un paiement mixte, c'est la plus grosse part ; un remboursement utilise un seul moyen, on en fait plusieurs si besoin.
5. Ventes rapides et commandes livrées, terminées ou annulées seulement. Une commande en cours resterait marquée payée.
6. Imports historiques exclus. Stock inchangé.
7. Points de fidélité retirés en proportion, seulement pour les ventes encaissées en caisse, les seules à en créditer.

## Base de données

Migration `20261229203033_remboursements_caisse` :

- `REMBOURSEMENT` ajouté à la contrainte en conservant les libellés déjà présents ;
- `refund_of_transaction_id` et `refund_reason`, obligatoires pour un remboursement et interdits ailleurs ;
- RPC `rembourser_transaction_atomic`, seul chemin d'écriture : verrou sur la vente, identifiant rejouable ;
- policy RLS restrictive qui interdit l'insertion directe d'un remboursement ;
- trigger qui empêche de baisser une vente sous le montant déjà remboursé ; la clé étrangère empêche sa suppression.

## Calculs

`payment_details` négatif fait foi. `totalRemboursements` est positif et déjà déduit de `totalRevenue`. `mobile_money` est désormais lu comme MTN MOMO, conformément à `normalize_payment_method` ; il était compté en Orange Money.

## Mise en production

1. Migration : faite le 2026-12-29.
2. Déploiement du code.

Retour arrière : code d'abord, puis `supabase/rollbacks/20261229203033_remboursements_caisse.down.sql`, qui s'arrête si des remboursements existent.

## Limites connues

- Les vues `customer_rfm` et le nombre de transactions du contexte IA comptent un remboursement comme une opération. Les montants, eux, sont justes.
- La purge définitive d'une commande remboursée retire les points sur le montant d'origine, sans tenir compte de ceux déjà retirés.
- Dans la répartition par moyen de paiement, un moyen dont le solde du jour est négatif n'est pas dessiné.
