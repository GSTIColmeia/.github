# Padrão de CI, Revisão IA e Banco — GSTIColmeia

Repositório central de automação da organização `GSTIColmeia` (runner self-hosted `clm-ntg-srv01`).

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
    uses: GSTIColmeia/.github/.github/workflows/ci-padrao.yml@main
    with:
      enable_supabase_db: false
      enable_deno_functions: false
      enable_playwright: false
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
    uses: GSTIColmeia/.github/.github/workflows/ai-pr-review.yml@main
    secrets:
      ROUTER_API_KEY: ${{ secrets.ROUTER_API_KEY }}
```

## 3. Action `actions/supabase-db-cache`
Restaura o volume Postgres do Supabase em ~5 s por hash SHA-256 de `supabase/migrations/` e cria `db_template` para testes SQL paralelos (`CREATE DATABASE worker_N TEMPLATE db_template` em ~0,1 s).

## 4. `.gitattributes` padrão
```gitattributes
supabase/migrations/** linguist-generated=true
```
