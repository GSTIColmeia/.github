# CI self-hosted — GSTIColmeia

Este repositório guarda a automação central da organização `GSTIColmeia`. Toda a CI roda em runners próprios. Não use `ubuntu-latest`.

## Máquinas

| Máquina | Runner | Função |
| --- | --- | --- |
| Integrator (`clm-ntg-srv01`) | `ci-fast` | Escopo, tipos, lint, Vitest, build, Deno e o `ci-ok`. |
| srv03 (`clm-oci-srv02-arm`) | `ci-db` | Banco (pgTAP), e2e e prova de concorrência. Usa Docker rootless. |
| CLM-OCI-SRV01 | `ci-light` | Só a revisão por IA. Guarda a chave do 9Router. |
| CLM-OCI-SRV00 | — | Monitor da CI. Abre e fecha issues `ci-alert`. |

## Como um repositório usa a CI

Crie `.github/workflows/ci.yml` com uma chamada ao workflow central. Fixe o commit (SHA), nunca uma branch.

```yaml
jobs:
  ci:
    uses: GSTIColmeia/.github/.github/workflows/ci.yml@<sha-validado>
    with:
      db: false
      ai_review: true          # só depois que o ci-light estiver no ar
    permissions:
      contents: read
      pull-requests: write     # exigido por ai_review
      issues: write            # exigido por ai_review
      actions: read            # exigido pelo ci-ok
```

O check obrigatório de merge é `ci / ci-ok`. Para trocar a versão, abra um PR que muda o SHA. Para voltar, restaure o SHA anterior.

`docs_checks_command` roda um comando em job próprio, em todo PR, inclusive no que só muda documentação. O `ci-ok` exige o resultado.

## Revisão por IA (`ai_review: true`)

- Roda no `ci-light`, só em PR pronto (não em rascunho).
- Lê o diff pela API do GitHub. Não faz checkout do código.
- A chave do 9Router fica em `/etc/ci-light/router.env`. Só o usuário `ci-light` lê o arquivo.
- Um achado crítico reprova o `ci-ok`. Se a IA não responde, o `ci-ok` passa com aviso.
- O diff enviado tem limite de 60.000 caracteres.

## Scan de segurança semanal (`security-scan.yml`)

- Roda o Strix no `ci-db`, uma vez por semana, de madrugada. Não bloqueia merge.
- Se achar problema na severidade de `fail_on` ou maior, abre uma issue `security-scan` no repositório.
- A chave do LLM fica em `/etc/colmeia-ci/strix.env` (só o usuário `ci-db` lê). O teto de gasto vem de `max_budget_usd`.
- O caller precisa de `permissions: contents: read` e `issues: write`.

## Scripts de instalação

Rode cada script no servidor indicado. Os scripts pedem os tokens sem mostrar o que você digita. Nunca cole token no chat.

| Script | Servidor |
| --- | --- |
| `infra/ci-server/setup-ci-server.sh fast` | ntg01 (runner `ci-fast`) |
| `infra/ci-server/setup-ci-server.sh db` | srv03 (runner `ci-db`, com Docker) |
| `infra/ci-server/install-probe.sh` | ntg01 (sonda de leitura para o monitor) |
| `infra/ci-server/setup-strix.sh` | srv03 (scan de segurança a cada 15 dias) |
| `infra/ci-light/setup-ci-light.sh` | CLM-OCI-SRV01 |
| `infra/monitor/setup-monitor.sh` | CLM-OCI-SRV00 |

Cada script aceita `--selftest` (ou, no monitor, roda uma vez e mostra o resultado).

## Action `actions/supabase-db-cache`

Guarda o volume Postgres do Supabase por hash de `supabase/migrations/`. Cria o banco `db_template` para testes paralelos.
