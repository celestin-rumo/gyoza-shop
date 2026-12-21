# shellcheck shell=bash disable=SC2034  # variables lues par les scripts qui incluent ce fichier
# Le SEUL fichier d'exploitation propre au projet : où vit chaque environnement sur le serveur, ce qu'une sauvegarde
# compte, comment on sait que l'application répond. Tout le reste de scripts/ops/ est commun à tous les dépôts du
# serveur et se copie tel quel.
# Usage : source env.sh <production|staging>
# Chaque valeur se surcharge par l'environnement (DB_CONTAINER=… scripts/ops/backup.sh …) : c'est ce qui permet
# d'éprouver les scripts sur une base jetable, loin du serveur (voir docs/sauvegardes.md, « Tester les scripts »).

# Le nom du projet sur le serveur : dossier de déploiement, dossier des sauvegardes, dossier de la copie hors serveur.
PROJECT="${PROJECT:-gyoza-shop}"
# Les conteneurs ne portent pas le nom du dépôt : gyoza-frontend, gyoza-backend, gyoza-database (container_name des
# fichiers compose), et gyoza-staging-… en recette.
CONTAINER_PREFIX="${CONTAINER_PREFIX:-gyoza}"

case "${1:-}" in
  production)
    DEPLOY_PATH="${DEPLOY_PATH:-/home/infra-edge/$PROJECT}"
    COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.prod.yml}"
    DB_CONTAINER="${DB_CONTAINER:-$CONTAINER_PREFIX-database}"
    BACKEND_CONTAINER="${BACKEND_CONTAINER:-$CONTAINER_PREFIX-backend}"
    FRONTEND_CONTAINER="${FRONTEND_CONTAINER:-$CONTAINER_PREFIX-frontend}"
    SITE_HOST="${SITE_HOST:-gyoza.celestinrumo.ch}"
    ;;
  staging)
    DEPLOY_PATH="${DEPLOY_PATH:-/home/infra-edge/$PROJECT-staging}"
    COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.staging.yml}"
    DB_CONTAINER="${DB_CONTAINER:-$CONTAINER_PREFIX-staging-database}"
    BACKEND_CONTAINER="${BACKEND_CONTAINER:-$CONTAINER_PREFIX-staging-backend}"
    FRONTEND_CONTAINER="${FRONTEND_CONTAINER:-$CONTAINER_PREFIX-staging-frontend}"
    SITE_HOST="${SITE_HOST:-staging.gyoza.celestinrumo.ch}"
    ;;
  *) echo "L'environnement doit être production ou staging (reçu « ${1:-} »)" >&2; exit 2 ;;
esac
ENVIRONMENT="$1"

# Le projet n'a pas de volume de fichiers envoyés : la sauvegarde ne contient que la base.
UPLOADS_MOUNT="${UPLOADS_MOUNT-}"
UPLOADS_VOLUME_NAME="${UPLOADS_VOLUME_NAME-}"

# Les rôles ne sont pas dans un pg_dump. La base n'accorde de droits à aucun autre rôle que le sien : aucun à créer.
ROLES_SQL=""

# ── Les requêtes du manifeste ────────────────────────────────────────────────────────────────────────────────────
# Sans guillemets doubles : elles passent par `psql -c "…"`. Vides : la ligne du manifeste reste vide.
# Les migrations sont celles de Flyway. Une base créée par une version d'avant Flyway (v1, schéma généré par
# Hibernate) n'a pas cette table : la requête ne renvoie alors rien, et la ligne du manifeste reste vide.
LAST_MIGRATION_SQL="SELECT version || ' ' || description FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1"
MIGRATION_COUNT_SQL="SELECT count(*) FROM flyway_schema_history WHERE success"
# Ce qu'une sauvegarde compte, et que la vérification recompte : si ces nombres ne se retrouvent pas après une
# restauration à blanc, la sauvegarde ne vaut rien. Une table absente (version plus ancienne) compte vide.
# La première est celle que restore.sh annonce à la fin. Les sept premières existent depuis la v1 ; les suivantes
# viennent avec la v2 (créneaux, matières premières, sessions de production).
COUNTED_TABLES="customer_orders order_items customers users account_tokens products pack_options slot_availability raw_materials raw_material_purchases production_sessions raw_material_usages session_participants product_outputs product_output_allocations"

# ── L'application répond-elle ? ──────────────────────────────────────────────────────────────────────────────────
# De l'intérieur du conteneur, sans rien exposer : c'est ce qu'attend wait-api.sh après une restauration ou un retour.
# Le backend n'a pas de point de santé : le catalogue public (/api/products) traverse Spring, la sécurité et la base.
api_healthy() {
  docker exec "$BACKEND_CONTAINER" curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:8080/api/products > /dev/null 2>&1
}

# Ce que smoke.sh demande après chaque déploiement, une vérification par ligne : « adresse  code attendu  [hôte] ».
# Par le réseau docker et le nom des conteneurs. L'hôte annoncé compte : le serveur Angular refuse tout hôte absent
# de sa liste (security.allowedHosts d'angular.json) ; le nom d'un conteneur n'y est pas.
SMOKE_NETWORK="${SMOKE_NETWORK:-traefik-proxy}"
SMOKE_CHECKS="${SMOKE_CHECKS-
http://$BACKEND_CONTAINER:8080/api/products 200
http://$FRONTEND_CONTAINER:4000/ 200 $SITE_HOST
http://$FRONTEND_CONTAINER:4000/nos-gyozas 200 $SITE_HOST
http://$FRONTEND_CONTAINER:4000/checkout 200 $SITE_HOST
}"
# Les redirections vérifiées de l'extérieur, par l'adresse publique : « adresse  code attendu  destination ».
# www → l'apex en 301, posée par Traefik (docker-compose.prod.yml), chemin et paramètres compris. En production
# seulement : la recette n'a pas de www.
if [ "$ENVIRONMENT" = production ]; then
  SMOKE_REDIRECTS="${SMOKE_REDIRECTS-
https://www.$SITE_HOST/nos-gyozas?source=test 301 https://$SITE_HOST/nos-gyozas?source=test
}"
else
  SMOKE_REDIRECTS="${SMOKE_REDIRECTS-}"
fi

# Ce que restore.sh rappelle à la fin : ce qu'une restauration de la base ne remet pas en ordre. Vide : rien à rappeler.
RESTORE_NOTE="À faire après la restauration : les commandes passées et les comptes créés après la sauvegarde ont disparu de la
base. Prévenir les personnes concernées (un compte se recrée, une commande se repasse), et recompter le stock : il est
revenu à sa valeur du moment de la sauvegarde (docs/sauvegardes.md, « Après une restauration »)."

# Le reste est commun à tous les dépôts.
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
