#!/usr/bin/env bash
# ci-monitor.sh — vigia a CI self-hosted da org GSTIColmeia. Roda a cada 5 minutos (systemd timer).
# Abre uma issue "ci-alert" em GSTIColmeia/.github quando algo falha e fecha sozinho quando volta ao normal.
# Toda segunda-feira, às 09h (São Paulo), abre uma issue "ci-report" com o resumo da semana.
# Configuração em /etc/ci-monitor/monitor.env (ver setup-monitor.sh).
set -uo pipefail

: "${GH_TOKEN:?GH_TOKEN ausente}"
ORG="${MONITOR_ORG:-GSTIColmeia}"
ALERT_REPO="${MONITOR_ALERT_REPO:-$ORG/.github}"
REPOS="${MONITOR_REPOS:-set365 altahu suporte-msp portal-mevam colmeia-gsti-site .github}"
EXPECTED_RUNNERS="${MONITOR_EXPECTED_RUNNERS:-ci-fast ci-db}"   # ci-light entra depois que existir
QUEUE_MIN="${MONITOR_QUEUE_MIN:-10}"
OFFLINE_MIN="${MONITOR_OFFLINE_MIN:-5}"
DISK_MAX="${MONITOR_DISK_MAX:-80}"
SWAP_MAX_MB="${MONITOR_SWAP_MAX_MB:-1024}"
PROBE_HOST="${MONITOR_PROBE_HOST:-}"
PROBE_KEY="${MONITOR_PROBE_KEY:-/etc/ci-monitor/probe_ed25519}"
STATE_DIR="${MONITOR_STATE_DIR:-/var/lib/ci-monitor}"
mkdir -p "$STATE_DIR"
NOW="$(date +%s)"

log() { printf '%s %s\n' "$(date -Is)" "$*"; }

api() { # api <método> <caminho> [dados json]
  local m="$1" p="$2" d="${3:-}"
  if [ -n "$d" ]; then
    curl -sS -X "$m" -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" "https://api.github.com$p" -d "$d"
  else
    curl -sS -X "$m" -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" "https://api.github.com$p"
  fi
}

iso_to_epoch() { date -d "$1" +%s 2>/dev/null || echo "$NOW"; }

# ---------------------------------------------------------------- alertas (issues)
OPEN_JSON="$(api GET "/repos/$ALERT_REPO/issues?labels=ci-alert&state=open&per_page=100")"
if ! jq -e 'type=="array"' >/dev/null 2>&1 <<<"$OPEN_JSON"; then
  log "ERRO: não consegui listar as issues de alerta: $(jq -r '.message? // "resposta inválida"' <<<"$OPEN_JSON")"; exit 1
fi
issue_number() { jq -r --arg k "<!-- ci-alert:$1 -->" '[.[]|select(.body!=null and (.body|contains($k)))][0].number // empty' <<<"$OPEN_JSON"; }
issue_body() { jq -r --arg k "<!-- ci-alert:$1 -->" '[.[]|select(.body!=null and (.body|contains($k)))][0].body // empty' <<<"$OPEN_JSON"; }

alert_open() { # alert_open <chave> <título> <detalhe>
  local key="$1" title="$2" detail="$3" n body
  body="$(printf '%s\n\n%s\n\n<!-- ci-alert:%s -->\nAberto pelo monitor em %s. Fecha sozinho quando o problema acabar.' "$title" "$detail" "$key" "$(date -Is)")"
  n="$(issue_number "$key")"
  if [ -z "$n" ]; then
    api POST "/repos/$ALERT_REPO/issues" "$(jq -n --arg t "[ci-alert] $title" --arg b "$body" '{title:$t,body:$b,labels:["ci-alert"]}')" >/dev/null
    log "ALERTA aberto: $key"
  fi
}
alert_close() { # alert_close <chave>
  local n; n="$(issue_number "$1")"
  [ -n "$n" ] || return 0
  api POST "/repos/$ALERT_REPO/issues/$n/comments" "$(jq -n '{body:"Voltou ao normal. O monitor fechou este alerta."}')" >/dev/null
  api PATCH "/repos/$ALERT_REPO/issues/$n" '{"state":"closed","state_reason":"completed"}' >/dev/null
  log "ALERTA fechado: $1"
}
alert_detail_from_body() { # alert_detail_from_body <corpo> <chave> — tira título, marcador e a linha de data
  awk -v k="<!-- ci-alert:$2 -->" 'NR == 1 { next } $0 == k { exit } { print }' <<<"$1" \
    | sed '1{/^$/d;}' | sed '${/^$/d;}'
}
alert_sync() { # alert_sync <chave> <título> <detalhe> — abre ou atualiza a issue do alerta
  local key="$1" title="$2" detail="$3" n body current_detail
  body="$(printf '%s\n\n%s\n\n<!-- ci-alert:%s -->\nAberto pelo monitor em %s. Fecha sozinho quando o problema acabar.' "$title" "$detail" "$key" "$(date -Is)")"
  n="$(issue_number "$key")"
  if [ -z "$n" ]; then
    api POST "/repos/$ALERT_REPO/issues" "$(jq -n --arg t "[ci-alert] $title" --arg b "$body" '{title:$t,body:$b,labels:["ci-alert"]}')" >/dev/null
    log "ALERTA aberto: $key"
  else
    current_detail="$(alert_detail_from_body "$(issue_body "$key")" "$key")"
    if [ "$current_detail" != "$detail" ]; then
      api PATCH "/repos/$ALERT_REPO/issues/$n" "$(jq -n --arg b "$body" '{body:$b}')" >/dev/null
      log "ALERTA atualizado: $key"
    fi
  fi
}
# A condição precisa durar N minutos: guarda o instante em que começou.
since_file() { echo "$STATE_DIR/since-$1"; }
duration_min() { # duration_min <chave> <condição: 1|0> -> imprime minutos em que a condição está ativa (0 se inativa)
  local f; f="$(since_file "$1")"
  if [ "$2" = 1 ]; then
    [ -f "$f" ] || echo "$NOW" > "$f"
    echo $(( (NOW - $(cat "$f")) / 60 ))
  else
    rm -f "$f"; echo 0
  fi
}

# Garante as labels (422 = já existe).
for l in ci-alert ci-report; do
  api POST "/repos/$ALERT_REPO/labels" "$(jq -n --arg n "$l" '{name:$n,color:"d93f0b"}')" >/dev/null 2>&1 || true
done

# ---------------------------------------------------------------- 1. runners online
RUNNERS="$(api GET "/orgs/$ORG/actions/runners?per_page=100")"
if jq -e '.runners' >/dev/null 2>&1 <<<"$RUNNERS"; then
  for want in $EXPECTED_RUNNERS; do
    status="$(jq -r --arg w "$want" '[.runners[]|select(.labels|map(.name)|index($w))][0].status // "ausente"' <<<"$RUNNERS")"
    down=0; [ "$status" = online ] || down=1
    mins="$(duration_min "runner-$want" "$down")"
    if [ "$down" = 1 ] && [ "$mins" -ge "$OFFLINE_MIN" ]; then
      alert_open "runner-$want" "Runner $want fora do ar" "Estado: **$status** há $mins minutos. Confira o serviço \`colmeia-runner.service\` do usuário $want no servidor."
    elif [ "$down" = 0 ]; then
      alert_close "runner-$want"
    fi
  done
else
  log "AVISO: sem acesso à lista de runners ($(jq -r '.message? // "?"' <<<"$RUNNERS")). O token precisa de 'Self-hosted runners: read' na org."
fi

# ---------------------------------------------------------------- 2. fila parada e 3. main vermelha
for repo in $REPOS; do
  key_repo="${repo#.}"; key_repo="${key_repo//\//-}"
  q="$(api GET "/repos/$ORG/$repo/actions/runs?status=queued&per_page=30")"
  oldest="$(jq -r '[.workflow_runs[]?.created_at]|sort|.[0] // empty' <<<"$q")"
  stuck=0; age=0
  if [ -n "$oldest" ]; then age=$(( (NOW - $(iso_to_epoch "$oldest")) / 60 )); [ "$age" -ge "$QUEUE_MIN" ] && stuck=1; fi
  if [ "$stuck" = 1 ]; then
    alert_open "queue-$key_repo" "Fila parada em $repo" "Há uma execução esperando runner há **$age minutos** (limite: $QUEUE_MIN)."
  else
    alert_close "queue-$key_repo"
  fi

  # Último resultado terminado na main (push ou agendada).
  m="$(api GET "/repos/$ORG/$repo/actions/runs?branch=main&status=completed&per_page=10")"
  last="$(jq -c '[.workflow_runs[]?|select(.event=="push" or .event=="schedule")|select(.conclusion=="success" or .conclusion=="failure")][0] // empty' <<<"$m")"
  if [ -n "$last" ]; then
    concl="$(jq -r .conclusion <<<"$last")"; url="$(jq -r .html_url <<<"$last")"; name="$(jq -r .name <<<"$last")"
    if [ "$concl" = failure ]; then
      alert_open "main-$key_repo" "main vermelha em $repo" "A última execução terminada na main falhou: **$name**. $url"
    else
      alert_close "main-$key_repo"
    fi
  fi
done

# ---------------------------------------------------------------- 4. disco, swap e OOM no servidor da Integrator
if [ -n "$PROBE_HOST" ] && [ -f "$PROBE_KEY" ]; then
  probe="$(ssh -i "$PROBE_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile=/etc/ci-monitor/known_hosts "ci-probe@$PROBE_HOST" 2>&1)" || probe=""
  disk="$(grep -o 'disk_pct=[0-9]*' <<<"$probe" | cut -d= -f2)"
  swap="$(grep -o 'swap_mb=[0-9]*' <<<"$probe" | cut -d= -f2)"
  oom="$(grep -o 'oom=[0-9]*' <<<"$probe" | cut -d= -f2)"
  if [ -z "$disk" ]; then
    mins="$(duration_min probe-down 1)"
    [ "$mins" -ge 15 ] && alert_open "probe-down" "Monitor sem acesso ao servidor da Integrator" "A sonda por SSH não respondeu há $mins minutos. Resposta: \`${probe:0:200}\`"
  else
    alert_close "probe-down"; duration_min probe-down 0 >/dev/null
    if [ "$disk" -gt "$DISK_MAX" ]; then alert_open "disk" "Disco da Integrator acima de ${DISK_MAX}%" "Uso atual: **${disk}%**."; else alert_close "disk"; fi
    if [ "$swap" -gt "$SWAP_MAX_MB" ]; then alert_open "swap" "Swap da Integrator acima de ${SWAP_MAX_MB} MB" "Uso atual: **${swap} MB**. O servidor está com pouca memória."; else alert_close "swap"; fi
    if [ "$oom" -gt 0 ]; then
      alert_open "oom" "Um processo morreu por falta de memória (OOM) na Integrator" "Foram **$oom** registros de OOM nos últimos 6 minutos. Veja \`journalctl -k | grep -i oom\`."
      echo "$NOW" > "$STATE_DIR/last-oom"
    elif [ -f "$STATE_DIR/last-oom" ] && [ $(( NOW - $(cat "$STATE_DIR/last-oom") )) -gt 1800 ]; then
      alert_close "oom"; rm -f "$STATE_DIR/last-oom"
    fi
  fi
fi

# ---------------------------------------------------------------- 5. minutos hospedados gastos (melhor esforço)
# Com a CI toda self-hosted, qualquer minuto hospedado indica um workflow fora do padrão (ex.: ubuntu-latest).
# Precisa de "Administration: read" na org e da cobrança avançada. Se a API recusar, só avisa no log.
bill="$(api GET "/organizations/$ORG/settings/billing/usage?year=$(date -u +%Y)&month=$(date -u +%-m)&day=$(date -u +%-d)")"
if jq -e '.usageItems' >/dev/null 2>&1 <<<"$bill"; then
  mins="$(jq '[.usageItems[]|select(.product=="Actions" and .unitType=="minutes")|.quantity]|add // 0|floor' <<<"$bill")"
  repos_hit="$(jq -r '[.usageItems[]|select(.product=="Actions" and .unitType=="minutes" and .quantity>0)|.repositoryName]|unique|join(", ")' <<<"$bill")"
  if [ "$mins" -gt 0 ]; then
    alert_open "hosted-minutes" "Minutos hospedados do GitHub gastos hoje" "**$mins** minutos hoje. Repositórios: ${repos_hit:-?}. Procure workflows com \`ubuntu-latest\`."
  else
    alert_close "hosted-minutes"
  fi
else
  log "AVISO: relatório de cobrança indisponível ($(jq -r '.message? // "?"' <<<"$bill")). Alerta de minutos hospedados desligado."
fi

# ---------------------------------------------------------------- 6. pendências do dono (etiquetas)
# Os 5 repositórios de código de $REPOS (o .github fica fora).
PENDING_REPOS=""
for repo in $REPOS; do [ "$repo" = ".github" ] || PENDING_REPOS+="$repo "; done
PENDING_ITEMS=""
for repo in $PENDING_REPOS; do
  j="$(api GET "/repos/$ORG/$repo/issues?labels=nivel-2-dono&state=open&per_page=100")"
  rows="$(jq -r --arg repo "$repo" '.[]? | select(.pull_request != null) | ["nivel-2-dono", $repo, (.number|tostring), .title, .html_url, .updated_at] | @tsv' <<<"$j" 2>/dev/null || true)"
  [ -n "$rows" ] && PENDING_ITEMS+="$rows"$'\n'
  j="$(api GET "/repos/$ORG/$repo/issues?labels=migration-retida&state=all&per_page=100")"
  rows="$(jq -r --arg repo "$repo" '.[]? | select(.pull_request != null) | select(.state == "open" or ((.pull_request.merged_at // "") != "")) | ["migration-retida", $repo, (.number|tostring), .title, .html_url, .updated_at] | @tsv' <<<"$j" 2>/dev/null || true)"
  [ -n "$rows" ] && PENDING_ITEMS+="$rows"$'\n'
  j="$(api GET "/repos/$ORG/$repo/issues?labels=security-scan&state=open&per_page=100")"
  rows="$(jq -r --arg repo "$repo" '.[]? | select(.pull_request == null) | ["security-scan", $repo, (.number|tostring), .title, .html_url, .updated_at] | @tsv' <<<"$j" 2>/dev/null || true)"
  [ -n "$rows" ] && PENDING_ITEMS+="$rows"$'\n'
done

pending_md() { # pending_md [alert|all]: alert filtra 24h (20 dias para security-scan)
  local mode="${1:-all}" pair kind heading k repo num title url updated ts age_sec age found
  for pair in "nivel-2-dono|PRs abertos com etiqueta nivel-2-dono" "migration-retida|PRs com etiqueta migration-retida (abertos ou mesclados)" "security-scan|Issues abertas com etiqueta security-scan"; do
    kind="${pair%%|*}"; heading="${pair#*|}"
    printf '### %s\n' "$heading"
    found=0
    while IFS=$'\t' read -r k repo num title url updated; do
      [ "$k" = "$kind" ] || continue
      ts="$(iso_to_epoch "$updated")"
      age_sec=$(( NOW - ts ))
      if [ "$mode" = alert ]; then
        if [ "$k" = "security-scan" ]; then
          [ "$age_sec" -gt 1728000 ] || continue
        else
          [ "$age_sec" -gt 86400 ] || continue
        fi
      fi
      found=1
      age=$(( age_sec / 3600 ))
      printf -- '- [%s#%s — %s](%s) — %sh\n' "$repo" "$num" "$title" "$url" "$age"
    done <<< "$PENDING_ITEMS"
    [ "$found" = 1 ] || printf -- '- nenhum\n'
  done
}

PENDING_DETAIL="$(pending_md all)"
ALERT_DETAIL="$(pending_md alert)"
PENDING_OLD=0
if [ -n "$PENDING_ITEMS" ]; then
  while IFS=$'\t' read -r kind repo num title url updated; do
    [ -n "$updated" ] || continue
    ts="$(iso_to_epoch "$updated")"
    age_sec=$(( NOW - ts ))
    if [ "$kind" = "security-scan" ]; then
      [ "$age_sec" -gt 1728000 ] && PENDING_OLD=1
    else
      [ "$age_sec" -gt 86400 ] && PENDING_OLD=1
    fi
  done <<< "$PENDING_ITEMS"
fi
if [ "$PENDING_OLD" = 1 ]; then
  alert_sync "pendencias-dono" "Pendências do dono" "$ALERT_DETAIL"
elif [ -z "$PENDING_ITEMS" ]; then
  alert_close "pendencias-dono"
fi

# ---------------------------------------------------------------- relatório semanal (segunda, 09h de São Paulo)
if [ "$(TZ=America/Sao_Paulo date +%u%H)" = "109" ] && [ "$(cat "$STATE_DIR/last-report" 2>/dev/null)" != "$(TZ=America/Sao_Paulo date +%F)" ]; then
  since="$(date -u -d '7 days ago' +%F)"
  rows="| Repositório | Sucesso | Falha | Cancelado |\n| --- | --- | --- | --- |\n"
  for repo in $REPOS; do
    c() { api GET "/repos/$ORG/$repo/actions/runs?status=$1&created=%3E%3D$since&per_page=1" | jq -r '.total_count // "?"'; }
    rows+="| $repo | $(c success) | $(c failure) | $(c cancelled) |\n"
  done
  body="$(printf 'Resumo dos últimos 7 dias (desde %s).\n\n%b\nRunners: %s\n\nAlertas ainda abertos: %s\n\nPendências do dono:\n\n%s' "$since" "$rows" \
    "$(jq -r '[.runners[]?|"\(.name)=\(.status)"]|join(", ")' <<<"$RUNNERS")" \
    "$(jq 'length' <<<"$OPEN_JSON")" \
    "$PENDING_DETAIL")"
  api POST "/repos/$ALERT_REPO/issues" "$(jq -n --arg t "[ci-report] Semana de $since" --arg b "$body" '{title:$t,body:$b,labels:["ci-report"]}')" >/dev/null
  TZ=America/Sao_Paulo date +%F > "$STATE_DIR/last-report"
  log "Relatório semanal aberto."
fi
log "ok"
