#!/usr/bin/env bash
# setup-monitor.sh — instala o monitor da CI no servidor CLM-OCI-SRV00.
# O monitor roda a cada 5 minutos (systemd timer) e abre issues "ci-alert" em GSTIColmeia/.github.
# Uso:   sudo bash setup-monitor.sh            (instala; pede o token sem mostrar o que é digitado)
#        sudo bash setup-monitor.sh --selftest (roda o monitor uma vez e mostra o resultado)
# Pode rodar de novo: o que já existe é mantido.
#
# Token (fine-grained, dono = org GSTIColmeia, só os repositórios da org), permissões mínimas:
#   - Organization: "Self-hosted runners" = Read      (lista de runners)
#   - Organization: "Administration" = Read           (relatório de minutos hospedados; opcional)
#   - Repository:   "Actions" = Read                  (fila e resultados da main)
#   - Repository:   "Issues" = Read and write         (abrir e fechar alertas; só no repositório .github)
#   - Repository:   "Metadata" = Read                 (vem junto)
set -euo pipefail

MON_USER=ci-monitor
CONF_DIR=/etc/ci-monitor
ENV_FILE="$CONF_DIR/monitor.env"
KEY_FILE="$CONF_DIR/probe_ed25519"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "rode com sudo."

if [ "${1:-}" = "--selftest" ]; then
  [ -f "$ENV_FILE" ] || die "rode a instalação primeiro."
  systemctl start ci-monitor.service || true
  journalctl -u ci-monitor.service -n 30 --no-pager
  systemctl list-timers ci-monitor.timer --no-pager
  exit 0
fi

command -v apt-get >/dev/null || die "este script espera Debian ou Ubuntu."
log "Instalando pacotes base"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl jq openssh-client ca-certificates

id "$MON_USER" >/dev/null 2>&1 || useradd --system --create-home --shell /usr/sbin/nologin "$MON_USER"
install -d -m 0750 -o root -g "$MON_USER" "$CONF_DIR"
install -d -m 0750 -o "$MON_USER" -g "$MON_USER" /var/lib/ci-monitor
install -m 0755 "$HERE/ci-monitor.sh" /usr/local/sbin/ci-monitor

read_secret() { local v; read -rsp "$1: " v </dev/tty; echo >&2; printf '%s' "$v"; }

if [ ! -s "$ENV_FILE" ]; then
  log "Configuração"
  token="$(read_secret "Token do GitHub (fine-grained, só leitura + issues; não aparece na tela)")"
  [ -n "$token" ] || die "token vazio."
  read -rp "Endereço do servidor da Integrator na tailnet (ex.: clm-ntg-srv01; vazio = sem checagem de disco/OOM): " probe_host </dev/tty
  umask 077
  { printf 'GH_TOKEN=%s\n' "$token"; [ -n "$probe_host" ] && printf 'MONITOR_PROBE_HOST=%s\n' "$probe_host"; } > "$ENV_FILE"
  unset token
  chown "$MON_USER:$MON_USER" "$ENV_FILE"; chmod 0400 "$ENV_FILE"
fi

# Chave SSH só para a sonda de leitura (a chave pública vai para a Integrator).
if [ ! -f "$KEY_FILE" ]; then
  ssh-keygen -q -t ed25519 -N '' -C "ci-monitor@$(hostname -s)" -f "$KEY_FILE"
  chown "$MON_USER:$MON_USER" "$KEY_FILE" "$KEY_FILE.pub"; chmod 0400 "$KEY_FILE"
fi
# shellcheck disable=SC1090
probe_host="$(set -a; . "$ENV_FILE"; echo "${MONITOR_PROBE_HOST:-}")"
if [ -n "$probe_host" ] && [ ! -s "$CONF_DIR/known_hosts" ]; then
  ssh-keyscan -t ed25519 "$probe_host" > "$CONF_DIR/known_hosts" 2>/dev/null || true
  chown "$MON_USER:$MON_USER" "$CONF_DIR/known_hosts"
  echo "Impressão digital do servidor $probe_host (confira com 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub' lá):"
  ssh-keygen -lf "$CONF_DIR/known_hosts" || true
fi

cat > /etc/systemd/system/ci-monitor.service <<'UNIT'
[Unit]
Description=Monitor da CI self-hosted (GSTIColmeia)
After=network-online.target
[Service]
Type=oneshot
User=ci-monitor
EnvironmentFile=/etc/ci-monitor/monitor.env
ExecStart=/usr/local/sbin/ci-monitor
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/ci-monitor
UNIT
cat > /etc/systemd/system/ci-monitor.timer <<'UNIT'
[Unit]
Description=Roda o monitor da CI a cada 5 minutos
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now ci-monitor.timer

log "Pronto."
if [ -n "$probe_host" ]; then
  echo "Falta 1 passo na Integrator ($probe_host). Rode lá, com esta chave pública:"
  echo "  sudo bash install-probe.sh \"$(cat "$KEY_FILE.pub")\""
fi
echo "Teste: sudo bash $0 --selftest"
