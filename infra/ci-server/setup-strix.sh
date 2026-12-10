#!/usr/bin/env bash
# setup-strix.sh — prepara o scan de segurança semanal (Strix) no servidor da Integrator, usuário ci-db.
# Instala o Strix com pipx em versão fixa e grava a chave do LLM em /etc/colmeia-ci/strix.env
# (legível só pelo usuário ci-db). Os valores secretos são pedidos sem aparecer na tela.
# Uso:   sudo bash setup-strix.sh              (instala e pede STRIX_LLM, chave e endereço do 9Router)
#        sudo bash setup-strix.sh --selftest   (confere versão, Docker rootless e permissões; não gasta LLM)
# Pode rodar de novo: o que já existe é mantido. Para atualizar o Strix, apague a linha STRIX_VERSION de versions.env.
set -euo pipefail

RUN_USER=ci-db
CONF_DIR=/etc/colmeia-ci
VERSIONS_FILE="$CONF_DIR/versions.env"
ENV_FILE="$CONF_DIR/strix.env"
log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "rode com sudo."
id "$RUN_USER" >/dev/null 2>&1 || die "usuário $RUN_USER não existe. Rode antes o setup-ci-server.sh."
uid="$(id -u "$RUN_USER")"
as_user() { runuser -u "$RUN_USER" -- env HOME="/home/$RUN_USER" XDG_RUNTIME_DIR="/run/user/$uid" DOCKER_HOST="unix:///run/user/$uid/docker.sock" PATH="/home/$RUN_USER/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"; }

if [ "${1:-}" = "--selftest" ]; then
  ok=1
  as_user strix --version || ok=0
  as_user docker info --format 'Docker rootless: {{.SecurityOptions}}' || ok=0
  perms="$(stat -c '%a %U' "$ENV_FILE")"; echo "strix.env: $perms (esperado: 400 $RUN_USER)"; [ "$perms" = "400 $RUN_USER" ] || ok=0
  grep -q '^STRIX_LLM=' "$ENV_FILE" && grep -q '^LLM_API_KEY=' "$ENV_FILE" || { echo "faltam STRIX_LLM ou LLM_API_KEY"; ok=0; }
  [ "$ok" = 1 ] && echo "SELFTEST OK" || { echo "SELFTEST COM FALHA"; exit 1; }
  exit 0
fi

log "Conferindo Python (o Strix pede 3.12 ou mais novo)"
apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 pipx curl jq
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,12) else 1)' || die "Python $(python3 -V) é mais antigo que 3.12."

mkdir -p "$CONF_DIR"; touch "$VERSIONS_FILE"
if ! grep -q '^STRIX_VERSION=' "$VERSIONS_FILE"; then
  v="$(curl -fsSL https://pypi.org/pypi/strix-agent/json | jq -r .info.version)"
  [ -n "$v" ] && [ "$v" != null ] || die "não consegui resolver a versão do strix-agent no PyPI."
  echo "STRIX_VERSION=$v" >> "$VERSIONS_FILE"
fi
# shellcheck disable=SC1090
source "$VERSIONS_FILE"
log "Instalando strix-agent==$STRIX_VERSION para $RUN_USER (pipx)"
as_user pipx install --force "strix-agent==$STRIX_VERSION"
as_user strix --version

if [ ! -s "$ENV_FILE" ]; then
  log "Configuração do LLM (o scan usa o 9Router; crie uma chave própria, com limite de gasto)"
  read -rp "STRIX_LLM (modelo no formato do LiteLLM, ex.: openai/<modelo>): " llm </dev/tty
  read -rp "LLM_API_BASE (endereço do 9Router, ex.: https://router.appscolmeia.com/v1; vazio = padrão do provedor): " base </dev/tty
  read -rsp "LLM_API_KEY (não aparece na tela): " key </dev/tty; echo >&2
  [ -n "$llm" ] && [ -n "$key" ] || die "STRIX_LLM e LLM_API_KEY são obrigatórios."
  umask 077
  { printf 'STRIX_LLM=%s\n' "$llm"; [ -n "$base" ] && printf 'LLM_API_BASE=%s\n' "$base"; printf 'LLM_API_KEY=%s\n' "$key"; } > "$ENV_FILE"
  unset key
  chown "$RUN_USER:$RUN_USER" "$ENV_FILE"; chmod 0400 "$ENV_FILE"
fi
log "Pronto. Rode: sudo bash $0 --selftest"
