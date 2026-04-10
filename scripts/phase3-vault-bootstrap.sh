#!/bin/bash
set -euo pipefail

# ============================================================
# Vault 초기 설정: KV 엔진, 정책, 시크릿 데이터 투입
# Phase 3 메인 스크립트에서 호출됨
# ============================================================

VAULT_ADDR="http://127.0.0.1:8200"
VAULT_TOKEN="root"

GREEN='\033[0;32m'
NC='\033[0m'
info() { echo -e "${GREEN}[INFO]${NC} $*"; }

export VAULT_ADDR VAULT_TOKEN

# ── 1. KV v2 시크릿 엔진 활성화 ──────────────────────────
info "KV v2 시크릿 엔진 활성화..."
vault secrets enable -path=secret -version=2 kv 2>/dev/null || true

# ── 2. 환경별 시크릿 데이터 투입 ─────────────────────────
info "환경별 시크릿 데이터 생성..."

# dev 환경
vault kv put secret/dev/db-credentials \
    DB_USERNAME="dev-admin" \
    DB_PASSWORD="dev-vault-password-$(openssl rand -hex 6)" \
    DB_HOST="postgresql://dev-db:5432/myapp"

# staging 환경
vault kv put secret/staging/db-credentials \
    DB_USERNAME="staging-admin" \
    DB_PASSWORD="staging-vault-password-$(openssl rand -hex 6)" \
    DB_HOST="postgresql://staging-db:5432/myapp"

# prod 환경
vault kv put secret/prod/db-credentials \
    DB_USERNAME="prod-admin" \
    DB_PASSWORD="prod-vault-password-$(openssl rand -hex 6)" \
    DB_HOST="postgresql://prod-db:5432/myapp"

# API 키 (멀티 앱 시나리오)
vault kv put secret/dev/api-keys \
    OPENAI_API_KEY="sk-dev-fake-key-12345" \
    SLACK_WEBHOOK="https://hooks.slack.com/services/dev/fake/webhook"

info "시크릿 데이터 투입 완료"

# ── 3. ESO 전용 정책 생성 ────────────────────────────────
info "ESO 전용 Vault 정책 생성..."

vault policy write eso-read-policy - <<'POLICY'
# ESO가 시크릿을 읽기만 할 수 있는 최소 권한 정책
path "secret/data/*" {
  capabilities = ["read"]
}
path "secret/metadata/*" {
  capabilities = ["read", "list"]
}
POLICY

# ── 4. ESO용 토큰 생성 ──────────────────────────────────
info "ESO 전용 토큰 생성..."

ESO_TOKEN=$(vault token create \
    -policy=eso-read-policy \
    -period=768h \
    -display-name="eso-operator" \
    -format=json | jq -r '.auth.client_token')

echo "$ESO_TOKEN" > /tmp/eso-vault-token
info "ESO 토큰 생성 완료 (read-only 정책)"

# ── 5. 검증 ──────────────────────────────────────────────
info "데이터 검증..."
echo ""
echo "  [dev/db-credentials]"
vault kv get -format=table secret/dev/db-credentials
echo ""
echo "  [dev/api-keys]"
vault kv get -format=table secret/dev/api-keys
