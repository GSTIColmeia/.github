# Padrão de CI, Revisão IA e Banco — GSTIColmeia

Repositório central de automação da organização `GSTIColmeia`. A CI usa o runner próprio `clm-ntg-srv01`. A revisão por IA usa um runner hospedado pelo GitHub.

## 1. `.github/workflows/ci.yml` (projetos novos ou migrados)
```yaml
name: CI

on:
  push:
    branches: [main]
    paths-ignore:
      - '**.md'
      - 'docs/**'
  pull_request:
    types: [opened, synchronize, reopened]

concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  ci:
    uses: GSTIColmeia/.github/.github/workflows/ci-padrao.yml@eb4a4d2979ece8b3a43e943642ca41d3238e9051
    with:
      enable_supabase_db: false
      enable_deno_functions: false
```

## 2. `.github/workflows/pr-review.yml`
```yaml
name: PR Review IA

on:
  pull_request:
    types: [opened, synchronize, reopened, labeled]

concurrency:
  group: pr-review-${{ github.event.pull_request.number }}
  cancel-in-progress: true

permissions:
  contents: read
  pull-requests: write
  issues: write

jobs:
  ai-review:
    uses: GSTIColmeia/.github/.github/workflows/ai-pr-review.yml@8fea666b603b9516b81ab8cc73f40c8a3a39fd64
    secrets:
      ROUTER_API_KEY: ${{ secrets.ROUTER_API_KEY }}
```

O secret `ROUTER_API_KEY` deve ser configurado no repositório consumidor por um mecanismo seguro. A revisão usa `cx/codex-auto-review` como modelo padrão e é consultiva. Ela atualiza o comentário anterior da automação e reutiliza o resultado quando o diff e o modelo não mudam. O conteúdo enviado tem limite de 60.000 caracteres e a solicitação define até 2.048 tokens de saída. O comentário informa quando a API sinaliza que um desses limites foi atingido.

Respostas HTTP temporárias recebem até duas novas tentativas com o mesmo modelo. A execução hospedada consome a franquia de Actions do proprietário do repositório. Com o orçamento atual da organização, o consumo pago adicional está bloqueado e a revisão pode ficar indisponível quando a franquia terminar.

Para atualizar um workflow, selecione um commit central validado, abra um PR alterando o SHA no projeto e confira os checks antes de integrá-lo. Para reverter, abra um PR restaurando o SHA anterior validado. Preserve o acesso às versões referenciadas por tags ou branches.

## 3. Action `actions/supabase-db-cache`
Restaura o volume Postgres do Supabase em ~5 s por hash SHA-256 de `supabase/migrations/` e cria `db_template` para testes SQL paralelos (`CREATE DATABASE worker_N TEMPLATE db_template` em ~0,1 s).

## 4. `.gitattributes` padrão
```gitattributes
supabase/migrations/** linguist-generated=true
```
