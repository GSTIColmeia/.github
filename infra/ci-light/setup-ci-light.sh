#!/usr/bin/env bash
# setup-ci-light.sh — prepara o servidor CLM-OCI-SRV01 (952 MiB de RAM) para a revisão por IA.
# Cria 1 runner com o rótulo "ci-light". Ele só chama a API do 9Router e a API do GitHub.
# Não instala Bun, Docker nem Node: o servidor não aguenta. Só jq, curl e git.
# Uso:   sudo bash setup-ci-light.sh            (instala; pede os segredos sem mostrar o que é digitado)
#        sudo bash setup-ci-light.sh --selftest (confere limite de memória, permissões e o 9Router)
# Pode rodar de novo: o que já existe é mantido.
set -euo pipefail

ORG_URL="${COLMEIA_GH_ORG_URL:-https://github.com/GSTIColmeia}"
RUNNER_GROUP="${COLMEIA_RUNNER_GROUP:-colmeia-review}"
ROUTER_BASE_URL="${COLMEIA_ROUTER_BASE_URL:-https://router.appscolmeia.com/v1}"
RUN_USER=ci-light
MEM_MAX="${COLMEIA_LIGHT_MEM:-600M}"
CONF_DIR=/etc/colmeia-ci
VERSIONS_FILE="$CONF_DIR/versions-light.env"
ROUTER_ENV=/etc/ci-light/router.env

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "rode com sudo."
command -v apt-get >/dev/null || die "este script espera Debian ou Ubuntu."

case "$(uname -m)" in
  x86_64)  A_RUNNER=x64 ;;
  aarch64) A_RUNNER=arm64 ;;
  *) die "arquitetura não suportada: $(uname -m)" ;;
esac

as_user() { # roda como o usuário do runner, com o systemd de usuário disponível
  local id; id="$(id -u "$RUN_USER")"
  runuser -u "$RUN_USER" -- env XDG_RUNTIME_DIR="/run/user/$id" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$id/bus" "$@"
}

selftest() {
  local ok=1 id got perms owner code
  id="$(id -u "$RUN_USER")"
  got="$(systemctl show "user-$id.slice" -p MemoryMax --value)"
  echo "MemoryMax do slice = $got (esperado $MEM_MAX)"
  as_user systemctl --user is-active colmeia-runner.service || ok=0
  perms="$(stat -c '%a' "$ROUTER_ENV")"; owner="$(stat -c '%U' "$ROUTER_ENV")"
  echo "router.env: dono=$owner permissão=$perms (esperado $RUN_USER 400)"
  { [ "$perms" = 400 ] && [ "$owner" = "$RUN_USER" ]; } || ok=0
  # Só o usuário do runner lê a chave. A chave nunca aparece na tela.
  code="$(runuser -u "$RUN_USER" -- bash -c "set -a; . '$ROUTER_ENV'; curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer \$ROUTER_API_KEY\" '$ROUTER_BASE_URL/models'")" || code=erro
  echo "9Router /models: HTTP $code (esperado 200)"
  [ "$code" = 200 ] || ok=0
  echo "Memória livre agora:"; free -m
  if [ "$ok" -eq 1 ]; then echo "SELFTEST OK"; else echo "SELFTEST COM FALHA"; exit 1; fi
  exit 0
}
[ "${1:-}" = "--selftest" ] && selftest

log "Instalando pacotes base"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl jq git ca-certificates dbus-user-session logrotate

# Com 952 MiB de RAM, o servidor precisa de swap como folga do sistema (o limite do runner não usa swap).
if [ "$(swapon --show --noheadings | wc -l)" -eq 0 ]; then
  log "Criando swap de 1 GB"
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
echo 'vm.swappiness=10' > /etc/sysctl.d/60-colmeia-ci.conf
sysctl -q -p /etc/sysctl.d/60-colmeia-ci.conf

# Versão do runner fixa: na primeira vez grava a mais nova; para atualizar, edite o arquivo e rode de novo.
mkdir -p "$CONF_DIR"; touch "$VERSIONS_FILE"
if ! grep -q '^RUNNER_VERSION=' "$VERSIONS_FILE"; then
  v="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')"
  [ -n "$v" ] && [ "$v" != null ] || die "não consegui resolver a versão do runner."
  echo "RUNNER_VERSION=$v" >> "$VERSIONS_FILE"
fi
# shellcheck disable=SC1090
source "$VERSIONS_FILE"
log "Versão fixa do runner: $RUNNER_VERSION"

# $2 = valor já recebido por variável de ambiente (execução sem terminal).
read_secret() { local v="${2:-}"; [ -n "$v" ] || { read -rsp "$1: " v </dev/tty; echo >&2; }; printf '%s' "$v"; }

log "Usuário e limite de memória ($MEM_MAX)"
id "$RUN_USER" >/dev/null 2>&1 || useradd -m -s /bin/bash "$RUN_USER"
loginctl enable-linger "$RUN_USER"
uid="$(id -u "$RUN_USER")"
systemctl start "user@$uid.service"
mkdir -p "/etc/systemd/system/user-$uid.slice.d"
printf '[Slice]\nMemoryMax=%s\nMemorySwapMax=0\n' "$MEM_MAX" > "/etc/systemd/system/user-$uid.slice.d/50-colmeia.conf"
systemctl daemon-reload

# Chave do 9Router: só o usuário ci-light lê. Ela não vai para o repositório nem para o GitHub.
if [ ! -s "$ROUTER_ENV" ]; then
  log "Chave do 9Router"
  key="$(read_secret "Chave de API do 9Router (não aparece na tela)" "${COLMEIA_ROUTER_KEY:-}")"
  [ -n "$key" ] || die "chave vazia."
  install -d -m 0750 -o root -g "$RUN_USER" "$(dirname "$ROUTER_ENV")"
  umask 077
  printf 'ROUTER_API_KEY=%s\nROUTER_BASE_URL=%s\n' "$key" "$ROUTER_BASE_URL" > "$ROUTER_ENV"
  unset key
  chown "$RUN_USER:$RUN_USER" "$ROUTER_ENV"; chmod 0400 "$ROUTER_ENV"
fi

rdir="/home/$RUN_USER/actions-runner"
if [ ! -d "$rdir" ]; then
  mkdir -p "$rdir"
  curl -fsSL "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-$A_RUNNER-$RUNNER_VERSION.tar.gz" | tar -xz -C "$rdir"
  chown -R "$RUN_USER:$RUN_USER" "$rdir"
  "$rdir/bin/installdependencies.sh" >/dev/null
fi
if [ ! -f "$rdir/.runner" ]; then
  export ACTIONS_RUNNER_INPUT_TOKEN; ACTIONS_RUNNER_INPUT_TOKEN="$(read_secret "Token de registro do runner (gerado agora no GitHub)" "${COLMEIA_RUNNER_TOKEN:-}")"
  runuser -u "$RUN_USER" -- bash -c "cd '$rdir' && ./config.sh --unattended --replace --url '$ORG_URL' \
    --runnergroup '$RUNNER_GROUP' --name '$(hostname -s)-$RUN_USER' --labels 'ci-light' --work _work"
  unset ACTIONS_RUNNER_INPUT_TOKEN
fi

unit_dir="/home/$RUN_USER/.config/systemd/user"; mkdir -p "$unit_dir"
cat > "$unit_dir/colmeia-runner.service" <<UNIT
[Unit]
Description=GitHub Actions runner (ci-light)
After=network-online.target
[Service]
WorkingDirectory=$rdir
ExecStart=$rdir/run.sh
Environment=PATH=/usr/local/bin:/usr/bin:/bin
Restart=always
RestartSec=5
TimeoutStopSec=60
[Install]
WantedBy=default.target
UNIT
chown -R "$RUN_USER:$RUN_USER" "/home/$RUN_USER/.config"
as_user systemctl --user daemon-reload
as_user systemctl --user enable --now colmeia-runner.service

# Limpeza diária da pasta de trabalho e rotação dos logs (o disco é pequeno).
cat > /etc/cron.d/colmeia-ci-light-cleanup <<CRON
23 4 * * * $RUN_USER find /home/$RUN_USER/actions-runner/_work -mindepth 1 -maxdepth 1 -mtime +1 -exec rm -rf {} + 2>/dev/null
CRON
cat > /etc/logrotate.d/colmeia-ci-light <<LOGR
/home/$RUN_USER/actions-runner/_diag/*.log {
  weekly
  rotate 4
  compress
  copytruncate
  missingok
  notifempty
}
LOGR

log "Pronto. O runner 'ci-light' deve aparecer 'Idle' no grupo '$RUNNER_GROUP'."
echo "Depois rode: sudo bash $0 --selftest"
