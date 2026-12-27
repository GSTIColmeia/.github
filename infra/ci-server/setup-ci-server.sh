#!/usr/bin/env bash
# setup-ci-server.sh — prepara UM servidor da CI self-hosted da org GSTIColmeia, com um único papel.
# Papéis: fast = runner ci-fast (sem Docker, limite de 4 GB; ex.: ntg01)
#         db   = runner ci-db (Docker rootless, limite de 8 GB, 1 GB de swap; ex.: srv03)
# Instala as ferramentas com versão fixa e define o limite de memória do papel.
# Uso:   sudo bash setup-ci-server.sh fast|db            (instala; pede o token sem mostrar o que é digitado)
#        sudo bash setup-ci-server.sh fast|db --selftest (confere limites e o runner; no db testa um container de 10 GB)
# Pode rodar de novo: o que já existe é mantido.
set -euo pipefail

ORG_URL="${COLMEIA_GH_ORG_URL:-https://github.com/GSTIColmeia}"
RUNNER_GROUP="${COLMEIA_RUNNER_GROUP:-colmeia-ci}"
DOCKER_MODE="${COLMEIA_DOCKER_MODE:-rootless}"   # rootless | system (plano B se o rootless não limitar memória)
TOOLS_DIR=/opt/colmeia-tools
CONF_DIR=/etc/colmeia-ci
VERSIONS_FILE="$CONF_DIR/versions.env"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }

ROLE="${1:-}"
# usuário:limite de memória:limite de swap:usa docker
# ci-db tem 1 GB de swap: o scan semanal do Strix (Docker + sandbox) bateu em 3 GB e foi morto pelo OOM killer.
case "$ROLE" in
  fast) RUNNERS=("ci-fast:4G:0:no") ;;
  db)   RUNNERS=("ci-db:8G:1G:yes") ;;
  *) die "passe o papel: fast ou db (ex.: sudo bash setup-ci-server.sh db)." ;;
esac

[ "$(id -u)" -eq 0 ] || die "rode com sudo."
command -v apt-get >/dev/null || die "este script espera Debian ou Ubuntu."

case "$(uname -m)" in
  x86_64)  A_RUNNER=x64;   A_BUN=x64;     A_DENO=x86_64-unknown-linux-gnu;  A_SB=amd64; A_NODE=x64 ;;
  aarch64) A_RUNNER=arm64; A_BUN=aarch64; A_DENO=aarch64-unknown-linux-gnu; A_SB=arm64; A_NODE=arm64 ;;
  *) die "arquitetura não suportada: $(uname -m)" ;;
esac

uid_of() { id -u "$1"; }
as_user() { # as_user <usuário> <comando...> — roda com o systemd de usuário disponível
  local u="$1"; shift
  local id; id="$(uid_of "$u")"
  runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$id" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$id/bus" "$@"
}

selftest() {
  local ok=1
  for r in "${RUNNERS[@]}"; do
    IFS=: read -r u mem swap docker <<<"$r"
    local id; id="$(uid_of "$u")"
    local got; got="$(systemctl show "user-$id.slice" -p MemoryMax --value)"
    echo "$u: MemoryMax do slice = $got (esperado $mem; swap máximo esperado $swap)"
    systemctl is-active --quiet "user@$id.service" || { echo "  user@$id não está ativo"; ok=0; }
    as_user "$u" systemctl --user is-active "colmeia-runner.service" || ok=0
  done
  if [ "$ROLE" = db ]; then
    echo "Teste de memória: um container do ci-db tenta usar 10 GB (o limite de 8 GB mais 1 GB de swap deve pará-lo)..."
    local out code=0 dh=()
    [ "$DOCKER_MODE" = rootless ] && dh=(DOCKER_HOST="unix:///run/user/$(uid_of ci-db)/docker.sock")
    # shellcheck disable=SC2016
    out="$(as_user ci-db env "${dh[@]}" docker run --rm alpine sh -c 'a=$(head -c 10000000000 /dev/zero | tr "\0" a); echo ALOCOU' 2>&1)" || code=$?
    echo "  código de saída: $code"
    if [ "$code" -ne 0 ] && ! grep -q ALOCOU <<<"$out"; then
      echo "  OK: o container foi parado pelo limite."
    else
      echo "  FALHOU: o container usou 10 GB sem ser parado. Use COLMEIA_DOCKER_MODE=system e monitore o OOM."; ok=0
    fi
  fi
  if [ "$ok" -eq 1 ]; then echo "SELFTEST OK"; else echo "SELFTEST COM FALHA"; exit 1; fi
  exit 0
}
[ "${2:-}" = "--selftest" ] && selftest

# ---------------------------------------------------------------- pacotes base
log "Instalando pacotes base"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl jq zstd unzip xz-utils git ca-certificates postgresql-client \
  uidmap dbus-user-session fuse-overlayfs slirp4netns logrotate

# ---------------------------------------------------------------- swap e swappiness
if [ "$(swapon --show --noheadings | wc -l)" -eq 0 ]; then
  log "Criando swap de 2 GB"
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
echo 'vm.swappiness=10' > /etc/sysctl.d/60-colmeia-ci.conf
sysctl -q -p /etc/sysctl.d/60-colmeia-ci.conf

# ---------------------------------------------------------------- versões fixas
# Na primeira execução o script resolve a versão mais nova e grava em $VERSIONS_FILE.
# Depois disso as versões ficam fixas: para atualizar, edite o arquivo e rode o script de novo.
mkdir -p "$CONF_DIR"
touch "$VERSIONS_FILE"
latest_gh() { curl -fsSL "https://api.github.com/repos/$1/releases/latest" | jq -r .tag_name | sed -E 's/^(bun-)?v//'; }
pin() { # pin <NOME> <comando que imprime a versão>
  if ! grep -q "^$1=" "$VERSIONS_FILE"; then
    local v; v="$("${@:2}")"; [ -n "$v" ] && [ "$v" != null ] || die "não consegui resolver a versão de $1."
    echo "$1=$v" >> "$VERSIONS_FILE"
  fi
}
pin RUNNER_VERSION   latest_gh actions/runner
pin BUN_VERSION      latest_gh oven-sh/bun
pin DENO_VERSION     latest_gh denoland/deno
pin SUPABASE_VERSION latest_gh supabase/cli
pin NODE_VERSION     bash -c "curl -fsSL https://nodejs.org/dist/index.json | jq -r '[.[]|select(.lts!=false)][0].version' | sed 's/^v//'"
# shellcheck disable=SC1090
source "$VERSIONS_FILE"
log "Versões fixas ($VERSIONS_FILE)"; cat "$VERSIONS_FILE"

install_tool() { # install_tool <nome> <versão> <url> <tipo: zip|tgz|txz> <caminho do binário dentro do pacote> <links...>
  local name="$1" ver="$2" url="$3" kind="$4" bin="$5"; shift 5
  local dir="$TOOLS_DIR/$name-$ver"
  if [ ! -d "$dir" ]; then
    log "Instalando $name $ver"
    local tmp; tmp="$(mktemp -d)"; mkdir -p "$dir"
    curl -fsSL "$url" -o "$tmp/pkg"
    case "$kind" in
      zip) unzip -q "$tmp/pkg" -d "$tmp/x" ;;
      tgz) mkdir "$tmp/x"; tar -xzf "$tmp/pkg" -C "$tmp/x" ;;
      txz) mkdir "$tmp/x"; tar -xJf "$tmp/pkg" -C "$tmp/x" ;;
    esac
    cp -a "$tmp/x"/. "$dir"/; rm -rf "$tmp"
  fi
  for l in "$@"; do ln -sfn "$dir/$bin/$l" "/usr/local/bin/${l##*/}"; done
}
install_tool bun "$BUN_VERSION" "https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION/bun-linux-$A_BUN.zip" zip "bun-linux-$A_BUN" bun
ln -sfn /usr/local/bin/bun /usr/local/bin/bunx
install_tool deno "$DENO_VERSION" "https://github.com/denoland/deno/releases/download/v$DENO_VERSION/deno-$A_DENO.zip" zip "." deno
install_tool supabase "$SUPABASE_VERSION" "https://github.com/supabase/cli/releases/download/v$SUPABASE_VERSION/supabase_linux_$A_SB.tar.gz" tgz "." supabase
install_tool node "$NODE_VERSION" "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-$A_NODE.tar.xz" txz "node-v$NODE_VERSION-linux-$A_NODE/bin" node npm npx corepack

if [ "$A_RUNNER" = x64 ] && ! dpkg -s google-chrome-stable >/dev/null 2>&1; then
  log "Instalando Google Chrome (versão congelada com apt-mark hold)"
  curl -fsSL https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb -o /tmp/chrome.deb
  apt-get install -y -qq /tmp/chrome.deb && rm -f /tmp/chrome.deb
  apt-mark hold google-chrome-stable >/dev/null
fi

# O Google não publica Chrome para Linux ARM64. O e2e usa o Chromium do Playwright.
if [ "$A_RUNNER" != x64 ] && [ "$ROLE" = db ] && ! command -v chromium >/dev/null; then
  log "Instalando Chromium (Playwright)"
  PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright npx -y playwright@1.66.1 install --with-deps --no-shell chromium
  chmod -R a+rX /opt/ms-playwright
  CHROMIUM_BIN="$(ls -d /opt/ms-playwright/chromium-*/chrome-linux*/chrome | tail -1)"
  ln -sfn "$CHROMIUM_BIN" /usr/local/bin/chromium
  # O AppArmor do Ubuntu bloqueia o sandbox do navegador sem este perfil.
  printf 'abi <abi/4.0>,\ninclude <tunables/global>\nprofile ci-chromium %s flags=(unconfined) {\n  userns,\n}\n' "$CHROMIUM_BIN" > /etc/apparmor.d/ci-chromium
  apparmor_parser -r /etc/apparmor.d/ci-chromium
fi

# ---------------------------------------------------------------- Docker (só o papel db)
if [ "$ROLE" = db ]; then
log "Instalando Docker"
if ! command -v docker >/dev/null; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$(. /etc/os-release && echo "$ID")/gpg" -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$(. /etc/os-release && echo "$ID") $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-ce-rootless-extras docker-buildx-plugin
  apt-mark hold docker-ce docker-ce-cli containerd.io docker-ce-rootless-extras >/dev/null
fi
if [ "$DOCKER_MODE" = rootless ]; then
  systemctl disable --now docker.service docker.socket >/dev/null 2>&1 || true
  # Ubuntu 24.04 bloqueia user namespace sem perfil do AppArmor para o rootlesskit.
  # O 26.04 já traz o perfil "rootlesskit"; um segundo perfil para o mesmo binário anula os dois.
  if [ -e /etc/apparmor.d/rootlesskit ]; then
    if [ -e /etc/apparmor.d/usr.bin.rootlesskit ]; then
      apparmor_parser -R /etc/apparmor.d/usr.bin.rootlesskit 2>/dev/null || true
      rm -f /etc/apparmor.d/usr.bin.rootlesskit
      systemctl restart apparmor.service
    fi
  elif [ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" = 1 ] && [ -d /etc/apparmor.d ]; then
    cat > /etc/apparmor.d/usr.bin.rootlesskit <<'EOF'
abi <abi/4.0>,
include <tunables/global>
/usr/bin/rootlesskit flags=(unconfined) {
  userns,
  include if exists <local/usr.bin.rootlesskit>
}
EOF
    systemctl restart apparmor.service
  fi
fi
fi

# ---------------------------------------------------------------- usuários e limites
# $2 = valor já recebido por variável de ambiente (execução sem terminal).
read_secret() { local v="${2:-}"; [ -n "$v" ] || { read -rsp "$1: " v </dev/tty; echo >&2; }; printf '%s' "$v"; }
reg_url_name="$(hostname -s)"

for r in "${RUNNERS[@]}"; do
  IFS=: read -r u mem swap docker <<<"$r"
  log "Usuário e limites: $u (memória $mem, docker=$docker)"
  id "$u" >/dev/null 2>&1 || useradd -m -s /bin/bash "$u"
  grep -q "^$u:" /etc/subuid || usermod --add-subuids 200000-265535 --add-subgids 200000-265535 "$u"
  loginctl enable-linger "$u"
  id_="$(uid_of "$u")"
  systemctl start "user@$id_.service"
  # Limite no slice do usuário: vale para o runner, os jobs e (no modo rootless) os containers.
  # MemorySwapMax limita o uso da swap por usuário. 0 deixa o limite rígido (o job morre ao bater no teto);
  # um valor pequeno (ci-db) deixa o job ficar lento em vez de morrer.
  mkdir -p "/etc/systemd/system/user-$id_.slice.d"
  printf '[Slice]\nMemoryMax=%s\nMemorySwapMax=%s\n' "$mem" "$swap" > "/etc/systemd/system/user-$id_.slice.d/50-colmeia.conf"
  systemctl daemon-reload

  # Docker rootless só no ci-db
  if [ "$docker" = yes ] && [ "$DOCKER_MODE" = rootless ] && ! [ -S "/run/user/$id_/docker.sock" ]; then
    as_user "$u" bash -c 'dockerd-rootless-setuptool.sh install' || die "Docker rootless falhou. Rode de novo com COLMEIA_DOCKER_MODE=system (plano B)."
    mkdir -p "/home/$u/.config/docker"
    echo '{"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}' > "/home/$u/.config/docker/daemon.json"
    chown -R "$u:$u" "/home/$u/.config"
    as_user "$u" systemctl --user restart docker.service
  fi
  [ "$docker" = yes ] && [ "$DOCKER_MODE" = system ] && { systemctl enable --now docker.service; usermod -aG docker "$u"; }

  # ------------------------------------------------------------ runner
  rdir="/home/$u/actions-runner"
  if [ ! -d "$rdir" ]; then
    mkdir -p "$rdir"
    curl -fsSL "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-$A_RUNNER-$RUNNER_VERSION.tar.gz" | tar -xz -C "$rdir"
    chown -R "$u:$u" "$rdir"
    "$rdir/bin/installdependencies.sh" >/dev/null
  fi
  if [ ! -f "$rdir/.runner" ]; then
    export ACTIONS_RUNNER_INPUT_TOKEN; ACTIONS_RUNNER_INPUT_TOKEN="$(read_secret "Token de registro do runner $u (gerado agora no GitHub)" "${COLMEIA_RUNNER_TOKEN:-}")"
    runuser -u "$u" -- bash -c "cd '$rdir' && ./config.sh --unattended --replace --url '$ORG_URL' \
      --runnergroup '$RUNNER_GROUP' --name '$reg_url_name-$u' --labels '$u' --work _work"
    unset ACTIONS_RUNNER_INPUT_TOKEN
  fi

  # unit do systemd de usuário
  unit_dir="/home/$u/.config/systemd/user"; mkdir -p "$unit_dir"
  extra_env=""; after=""
  if [ "$docker" = yes ] && [ "$DOCKER_MODE" = rootless ]; then
    extra_env='Environment=DOCKER_HOST=unix://%t/docker.sock'; after='After=docker.service'
  fi
  cat > "$unit_dir/colmeia-runner.service" <<EOF
[Unit]
Description=GitHub Actions runner ($u)
After=network-online.target
$after
[Service]
WorkingDirectory=$rdir
ExecStart=$rdir/run.sh
Environment=PATH=/usr/local/bin:/usr/bin:/bin
$extra_env
Restart=always
RestartSec=5
TimeoutStopSec=60
[Install]
WantedBy=default.target
EOF
  chown -R "$u:$u" "/home/$u/.config"
  as_user "$u" systemctl --user daemon-reload
  as_user "$u" systemctl --user enable --now colmeia-runner.service
done

# ---------------------------------------------------------------- limpeza e logs
log "Instalando limpeza (só age com disco acima de 80% e sem job rodando)"
cat > /usr/local/sbin/colmeia-ci-cleanup <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
users="$(cut -d: -f1 /etc/passwd | grep -E '^ci-(fast|db)$' || true)"  # só os runners deste servidor
for u in $users; do pgrep -u "$u" -f Runner.Worker >/dev/null && { echo "job em andamento: adiado"; exit 0; }; done
if id ci-db >/dev/null 2>&1; then  # teto de 20 GB para o cache de build do Docker (só no ci-db)
  id_="$(id -u ci-db)"
  runuser -u ci-db -- env XDG_RUNTIME_DIR="/run/user/$id_" DOCKER_HOST="unix:///run/user/$id_/docker.sock" docker builder prune -af --keep-storage 20GB >/dev/null 2>&1 || true
fi
use="$(df --output=pcent /home | tail -n1 | tr -dc 0-9)"
[ "$use" -gt 80 ] || exit 0
for u in $users; do
  id_="$(id -u "$u")"; env_=(env XDG_RUNTIME_DIR="/run/user/$id_" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$id_/bus")
  runuser -u "$u" -- "${env_[@]}" systemctl --user stop colmeia-runner.service
  rm -rf "/home/$u/actions-runner/_work/"* 2>/dev/null || true
  if [ "$u" = ci-db ]; then runuser -u "$u" -- "${env_[@]}" DOCKER_HOST="unix:///run/user/$id_/docker.sock" docker system prune -af >/dev/null 2>&1 || true; fi
  runuser -u "$u" -- "${env_[@]}" systemctl --user start colmeia-runner.service
done
echo "limpeza feita; disco agora em $(df --output=pcent /home | tail -n1 | tr -d ' ')"
EOF
chmod +x /usr/local/sbin/colmeia-ci-cleanup
echo '17 * * * * root /usr/local/sbin/colmeia-ci-cleanup >> /var/log/colmeia-ci-cleanup.log 2>&1' > /etc/cron.d/colmeia-ci-cleanup
cat > /etc/logrotate.d/colmeia-ci <<'EOF'
/home/ci-*/actions-runner/_diag/*.log /var/log/colmeia-ci-cleanup.log {
  weekly
  rotate 4
  compress
  copytruncate
  missingok
  notifempty
}
EOF

log "Pronto. Confira: o runner ${RUNNERS[0]%%:*} deve aparecer 'Idle' em GitHub > GSTIColmeia > Settings > Actions > Runners."
echo "Depois rode: sudo bash $0 $ROLE --selftest"
