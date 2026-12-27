#!/usr/bin/env bash
# colmeia-db-cache: Cache local por hash SHA-256 de migrations Supabase + TEMPLATE DB para testes paralelos.
# Uso: db-cache.sh [db|stack] [--with-template]
set -euo pipefail

MODE="${1:-db}"
shift || true

if [ "$MODE" = "clone" ]; then
  TARGET_DB="${1:?Uso: db-cache.sh clone <nome_db>}"
  PROJ_ID=$(sed -n 's/^project_id *= *"\([^"]*\)".*/\1/p' supabase/config.toml | head -n 1 | tr -d '\r')
  PG_CONTAINER="supabase_db_${PROJ_ID}"
  docker exec "$PG_CONTAINER" psql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS ${TARGET_DB} WITH (FORCE)" \
    -c "CREATE DATABASE ${TARGET_DB} TEMPLATE db_template" \
    -c "INSERT INTO pg_db_role_setting (setdatabase, setrole, setconfig) SELECT (SELECT oid FROM pg_database WHERE datname='${TARGET_DB}'), s.setrole, s.setconfig FROM pg_db_role_setting s JOIN pg_database d ON d.oid = s.setdatabase WHERE d.datname = 'postgres'" >/dev/null
  exit 0
fi

if [ "$MODE" = "drop-clone" ]; then
  TARGET_DB="${1:?Uso: db-cache.sh drop-clone <nome_db>}"
  PROJ_ID=$(sed -n 's/^project_id *= *"\([^"]*\)".*/\1/p' supabase/config.toml | head -n 1 | tr -d '\r')
  PG_CONTAINER="supabase_db_${PROJ_ID}"
  docker exec "$PG_CONTAINER" psql -U supabase_admin -d template1 -c "DROP DATABASE IF EXISTS ${TARGET_DB} WITH (FORCE)" >/dev/null 2>&1 || true
  exit 0
fi
CREATE_TEMPLATE="false"
for arg in "$@"; do
  case "$arg" in
    --with-template) CREATE_TEMPLATE="true" ;;
  esac
done

if [ ! -f supabase/config.toml ]; then
  echo "[db-cache] Erro: supabase/config.toml nao encontrado." >&2
  exit 1
fi

PROJ_ID=$(sed -n 's/^project_id *= *"\([^"]*\)".*/\1/p' supabase/config.toml | head -n 1 | tr -d '\r')
if [ -z "$PROJ_ID" ]; then
  echo "[db-cache] Erro: project_id nao encontrado em supabase/config.toml." >&2
  exit 1
fi

VOL="supabase_db_${PROJ_ID}"
PG_CONTAINER="supabase_db_${PROJ_ID}"
CACHE_DIR="${COLMEIA_PG_CACHE_DIR:-$HOME/.cache/pg-dumps}"
mkdir -p "$CACHE_DIR"

REPO_SLUG=$(basename "${GITHUB_REPOSITORY:-$(pwd)}" | tr -cd 'a-zA-Z0-9_-')
START_FLAGS="${SUPABASE_START_FLAGS:--x studio,mailpit,logflare,vector,imgproxy,supavisor}"
HELPER_IMAGE="${COLMEIA_PG_HELPER_IMAGE:-postgres:17.12}"

HASH=$(
  {
    sha256sum supabase/config.toml
    [ -f supabase/roles.sql ] && sha256sum supabase/roles.sql || true
    [ -f supabase/seed.sql ] && sha256sum supabase/seed.sql || true
    if [ -d supabase/migrations ]; then
      LC_ALL=C find supabase/migrations -maxdepth 1 -type f -name '*.sql' | LC_ALL=C sort | xargs -r sha256sum
    fi
  } | sha256sum | awk '{print substr($1,1,16)}'
)

CACHE_FILE="${CACHE_DIR}/${REPO_SLUG}-${HASH}.tar.zst"
echo "[db-cache] Repo=${REPO_SLUG} Mode=${MODE} Hash=${HASH}"

start_supabase() {
  if [ "$MODE" = "stack" ]; then
    # shellcheck disable=SC2086
    supabase start $START_FLAGS
  else
    supabase db start
  fi
}

HIT="false"
if [ -s "$CACHE_FILE" ]; then
  if zstd -tq "$CACHE_FILE" 2>/dev/null; then
    HIT="true"
  else
    echo "[db-cache] Cache corrompido detectado, removendo: $CACHE_FILE"
    rm -f "$CACHE_FILE"
  fi
fi

supabase stop --no-backup >/dev/null 2>&1 || true
docker ps -aq --filter "label=com.supabase.cli.project=${PROJ_ID}" | xargs -r docker rm -f >/dev/null 2>&1 || true
docker rm -f "$PG_CONTAINER" >/dev/null 2>&1 || true
docker volume ls -q --filter "label=com.supabase.cli.project=${PROJ_ID}" | xargs -r docker volume rm -f >/dev/null 2>&1 || true
docker volume rm -f "$VOL" >/dev/null 2>&1 || true

if [ "$HIT" = "true" ]; then
  t0=$(date +%s)
  echo "[db-cache] CACHE HIT -> restaurando volume $VOL..."
  # Em Docker rootless o arquivo do cache pode ficar com dono diferente do usuário do runner. Atualizar a data é só higiene.
  touch -c "$CACHE_FILE" 2>/dev/null || true
  docker volume create "$VOL" >/dev/null
  docker run --rm -v "${VOL}:/pgdata" -v "${CACHE_DIR}:/cache:ro" "$HELPER_IMAGE" \
    tar -I 'zstd -d' -xf "/cache/$(basename "$CACHE_FILE")" -C /pgdata
  start_supabase
  t1=$(date +%s)
  echo "[db-cache] Banco pronto via cache em $((t1-t0))s."
else
  t0=$(date +%s)
  echo "[db-cache] CACHE MISS -> aplicando migrations do zero..."
  start_supabase
  echo "[db-cache] Salvando snapshot em $CACHE_FILE..."
  docker stop "$PG_CONTAINER" >/dev/null
  TMP_NAME=".tmp-${REPO_SLUG}-${HASH}-$$.tar.zst"
  UID_GID="$(id -u):$(id -g)"
  # Em Docker rootless, o root do container já é o usuário do runner. Um chown para o uid real jogaria o arquivo
  # para um uid secundário e o runner perderia o dono dele. Só faça chown em Docker comum.
  if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
    CHOWN_CMD="true"
  else
    CHOWN_CMD="chown '${UID_GID}' '/cache/${TMP_NAME}'"
  fi
  docker run --rm -v "${VOL}:/pgdata:ro" -v "${CACHE_DIR}:/cache" "$HELPER_IMAGE" \
    sh -c "tar -I 'zstd -1 -T0' -cf '/cache/${TMP_NAME}' -C /pgdata . && ${CHOWN_CMD}"
  mv -f "${CACHE_DIR}/${TMP_NAME}" "$CACHE_FILE"
  docker start "$PG_CONTAINER" >/dev/null
  # O "supabase status" falha enquanto o container não está saudável. Só o pg_isready não basta.
  for _ in $(seq 240); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$PG_CONTAINER")" = healthy ] && break
    sleep 0.5
  done
  [ "$(docker inspect -f '{{.State.Health.Status}}' "$PG_CONTAINER")" = healthy ]
  t1=$(date +%s)
  echo "[db-cache] Migrations aplicadas e cache salvo em $((t1-t0))s."
fi

if [ "$CREATE_TEMPLATE" = "true" ]; then
  echo "[db-cache] Criando banco db_template para testes paralelos..."
  docker exec "$PG_CONTAINER" psql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 -c \
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='postgres' AND pid <> pg_backend_pid();" >/dev/null
  docker exec "$PG_CONTAINER" psql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 -c \
    "DROP DATABASE IF EXISTS db_template;" >/dev/null
  docker exec "$PG_CONTAINER" psql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 -c \
    "CREATE DATABASE db_template TEMPLATE postgres;" >/dev/null
  echo "[db-cache] db_template pronto."
fi
