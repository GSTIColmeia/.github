#!/usr/bin/env bash
# install-probe.sh — instala, no servidor da Integrator, uma sonda de leitura para o monitor (CLM-OCI-SRV00).
# A sonda só imprime 3 números: disco (%), swap usada (MB) e OOMs dos últimos 6 minutos.
# O monitor entra por SSH com uma chave que só pode rodar a sonda (nada mais).
# Uso: sudo bash install-probe.sh "<chave pública ssh do monitor>"
set -euo pipefail
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "rode com sudo."
PUBKEY="${1:-}"
case "$PUBKEY" in ssh-ed25519\ *) ;; *) die "passe a chave pública ssh-ed25519 do monitor entre aspas." ;; esac

cat > /usr/local/sbin/colmeia-ci-probe <<'PROBE'
#!/usr/bin/env bash
# Imprime: disk_pct=<n> swap_mb=<n> oom=<n>
disk="$(df --output=pcent /home | tail -n1 | tr -dc 0-9)"
swap="$(free -m | awk '/^Swap:/ {print $3}')"
oom="$(journalctl -k --since '-6min' --no-pager 2>/dev/null | grep -ciE 'out of memory|oom-kill' || true)"
echo "disk_pct=${disk:-0} swap_mb=${swap:-0} oom=${oom:-0}"
PROBE
chmod 0755 /usr/local/sbin/colmeia-ci-probe

id ci-probe >/dev/null 2>&1 || useradd -m -s /bin/bash ci-probe
usermod -aG systemd-journal ci-probe
install -d -m 0700 -o ci-probe -g ci-probe /home/ci-probe/.ssh
# "restrict" desliga terminal, port forwarding e agente. "command" força rodar só a sonda.
printf 'restrict,command="/usr/local/sbin/colmeia-ci-probe" %s\n' "$PUBKEY" > /home/ci-probe/.ssh/authorized_keys
chown ci-probe:ci-probe /home/ci-probe/.ssh/authorized_keys; chmod 0600 /home/ci-probe/.ssh/authorized_keys
# O usuário nunca usa senha.
passwd -l ci-probe >/dev/null
echo "Sonda instalada. Teste local: sudo -u ci-probe /usr/local/sbin/colmeia-ci-probe"
sudo -u ci-probe /usr/local/sbin/colmeia-ci-probe
