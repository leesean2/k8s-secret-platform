#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 3: External Secrets Operator + HashiCorp Vault
# 시크릿 원본을 클러스터 밖(Vault)에 격리하고 자동 동기화
# ============================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${CYAN}══════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}══════════════════════════════════════════════════${NC}\n"; }

# ── 1. Vault 설치 (dev 모드) ─────────────────────────────
install_vault() {
    step "Step 1: HashiCorp Vault 설치 (dev 모드)"

    if kubectl get pods -n vault -l app.kubernetes.io/name=vault 2>/dev/null | grep -q Running; then
        warn "Vault가 이미 실행 중입니다. 스킵."
        return 0
    fi

    helm install vault hashicorp/vault \
        --namespace vault --create-namespace \
        --values "$PROJECT_ROOT/phase3/vault-values.yaml" \
        --wait --timeout 3m

    kubectl wait --for=condition=Ready pods \
        -l app.kubernetes.io/name=vault \
        -n vault --timeout=120s

    info "Vault 설치 완료 ✓"
    info "Vault UI: http://localhost:30200 (Token: root)"
}

# ── 2. vault CLI 설치 ────────────────────────────────────
install_vault_cli() {
    step "Step 2: vault CLI 설치"

    if command -v vault &>/dev/null; then
        warn "vault CLI가 이미 설치되어 있습니다: $(vault version)"
        return 0
    fi

    info "vault CLI 다운로드 중..."
    VAULT_VERSION="1.18.3"
    wget -q "https://releases.hashicorp.com/vault/${VAULT_VERSION}/vault_${VAULT_VERSION}_linux_amd64.zip" \
        -O /tmp/vault.zip

    sudo apt-get install -y unzip -qq 2>/dev/null || true
    unzip -o /tmp/vault.zip -d /tmp
    sudo install -m 755 /tmp/vault /usr/local/bin/vault
    rm -f /tmp/vault.zip /tmp/vault

    info "vault CLI 설치 완료: $(vault version)"
}

# ── 3. Vault 포트포워딩 & 부트스트랩 ─────────────────────
bootstrap_vault() {
    step "Step 3: Vault 부트스트랩 (KV 엔진 + 정책 + 시크릿)"

    # 포트포워딩 (백그라운드)
    info "Vault 포트포워딩 시작 (8200)..."
    kubectl port-forward svc/vault -n vault 8200:8200 &>/dev/null &
    PF_PID=$!

    # 포트포워딩 준비 대기
    sleep 3

    # 연결 확인
    if ! vault status -address="http://127.0.0.1:8200" &>/dev/null; then
        error "Vault에 연결할 수 없습니다. 포트포워딩을 확인하세요."
    fi

    info "Vault 연결 확인 ✓"

    # 부트스트랩 실행
    bash "$PROJECT_ROOT/scripts/phase3-vault-bootstrap.sh"

    # 포트포워딩 종료
    kill $PF_PID 2>/dev/null || true

    info "Vault 부트스트랩 완료 ✓"
}

# ── 4. External Secrets Operator 설치 ────────────────────
install_eso() {
    step "Step 4: External Secrets Operator 설치"

    if kubectl get deployment -n external-secrets 2>/dev/null | grep -q external-secrets; then
        warn "ESO가 이미 설치되어 있습니다. 스킵."
        return 0
    fi

    helm install external-secrets external-secrets/external-secrets \
        --namespace external-secrets --create-namespace \
        --values "$PROJECT_ROOT/phase3/eso-values.yaml" \
        --wait --timeout 3m

    kubectl wait --for=condition=Ready pods \
        -l app.kubernetes.io/name=external-secrets \
        -n external-secrets --timeout=120s

    info "ESO 설치 완료 ✓"
}

# ── 5. ClusterSecretStore 구성 ───────────────────────────
configure_secret_store() {
    step "Step 5: ClusterSecretStore 구성 (Vault 연결)"

    # ESO용 Vault 토큰을 Secret으로 생성
    ESO_TOKEN=$(cat /tmp/eso-vault-token)

    # 매니페스트의 PLACEHOLDER를 실제 토큰으로 대체하여 적용
    sed "s/PLACEHOLDER/${ESO_TOKEN}/" \
        "$PROJECT_ROOT/manifests/external-secrets/cluster-secret-store.yaml" \
        | kubectl apply -f -

    # SecretStore 상태 확인 (최대 30초 대기)
    info "ClusterSecretStore 상태 확인 중..."
    for i in $(seq 1 30); do
        STATUS=$(kubectl get clustersecretstore vault-backend -o jsonpath='{.status.conditions[0].status}' 2>/dev/null || echo "Unknown")
        if [ "$STATUS" = "True" ]; then
            info "ClusterSecretStore 연결 성공! (${i}초)"
            break
        fi
        sleep 1
    done

    if [ "$STATUS" != "True" ]; then
        warn "ClusterSecretStore가 아직 Ready가 아닙니다. 상태 확인:"
        kubectl get clustersecretstore vault-backend -o yaml | tail -20
        echo ""
        warn "Vault 서비스 DNS를 확인하세요: vault.vault.svc.cluster.local:8200"
    fi

    rm -f /tmp/eso-vault-token
}

# ── 6. ExternalSecret 리소스 배포 ────────────────────────
deploy_external_secrets() {
    step "Step 6: ExternalSecret 리소스 배포 (Vault → K8s Secret 동기화)"

    kubectl apply -f "$PROJECT_ROOT/manifests/external-secrets/external-secrets.yaml"

    # 동기화 대기
    info "Vault → K8s Secret 동기화 대기 중..."
    sleep 10

    for NS in dev staging prod; do
        echo ""
        info "[$NS] ExternalSecret 상태:"
        kubectl get externalsecret -n "$NS"
    done

    # 동기화된 Secret 값 검증
    echo ""
    info "── 동기화 검증: dev 환경 ──"
    echo ""
    echo "  [Vault 원본에서 가져온 DB 크리덴셜]"
    for KEY in DB_USERNAME DB_PASSWORD DB_HOST; do
        VAL=$(kubectl get secret vault-db-credentials -n dev -o jsonpath="{.data.${KEY}}" 2>/dev/null | base64 -d)
        echo "  $KEY = $VAL"
    done

    echo ""
    echo "  [Vault 원본에서 가져온 API 키]"
    for KEY in OPENAI_API_KEY SLACK_WEBHOOK; do
        VAL=$(kubectl get secret vault-api-keys -n dev -o jsonpath="{.data.${KEY}}" 2>/dev/null | base64 -d)
        echo "  $KEY = $VAL"
    done
}

# ── 7. 자동 갱신 데모 ────────────────────────────────────
auto_refresh_demo() {
    step "Step 7: 자동 갱신 데모 (Vault에서 비밀번호 변경 → K8s Secret 자동 업데이트)"

    # 포트포워딩
    kubectl port-forward svc/vault -n vault 8200:8200 &>/dev/null &
    PF_PID=$!
    sleep 3

    export VAULT_ADDR="http://127.0.0.1:8200"
    export VAULT_TOKEN="root"

    # 현재 값 확인
    BEFORE=$(kubectl get secret vault-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' | base64 -d)
    info "변경 전 DB_PASSWORD: $BEFORE"

    # Vault에서 비밀번호 변경
    NEW_PASSWORD="rotated-password-$(date +%s)"
    info "Vault에서 비밀번호 변경 → $NEW_PASSWORD"

    vault kv put secret/dev/db-credentials \
        DB_USERNAME="dev-admin" \
        DB_PASSWORD="$NEW_PASSWORD" \
        DB_HOST="postgresql://dev-db:5432/myapp"

    # ESO refreshInterval (1분) 대기
    info "ESO 동기화 대기 중 (refreshInterval: 1m)..."
    info "  최대 70초 대기합니다..."

    for i in $(seq 1 70); do
        CURRENT=$(kubectl get secret vault-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' 2>/dev/null | base64 -d)
        if [ "$CURRENT" = "$NEW_PASSWORD" ]; then
            info "✅ 자동 갱신 성공! (${i}초 소요)"
            info "  변경 전: $BEFORE"
            info "  변경 후: $CURRENT"
            kill $PF_PID 2>/dev/null || true
            return 0
        fi
        printf "."
        sleep 1
    done

    echo ""
    warn "타임아웃 — ExternalSecret 상태를 확인하세요:"
    kubectl get externalsecret vault-db-credentials -n dev -o yaml | tail -20

    kill $PF_PID 2>/dev/null || true
}

# ── 8. 아키텍처 비교 ─────────────────────────────────────
architecture_summary() {
    step "Phase 3 아키텍처 요약"

    echo ""
    echo "  ┌─────────────────────────────────────────────────────────┐"
    echo "  │          Sealed Secrets vs External Secrets 비교         │"
    echo "  │                                                         │"
    echo "  │  Sealed Secrets (Phase 2)                               │"
    echo "  │    시크릿 암호화 → Git 커밋 → 클러스터에서 복호화       │"
    echo "  │    ✅ GitOps 완전 호환                                   │"
    echo "  │    ⚠️  시크릿 원본이 Git 히스토리에 남을 수 있음          │"
    echo "  │                                                         │"
    echo "  │  External Secrets (Phase 3)                             │"
    echo "  │    시크릿 원본은 Vault에만 → ESO가 자동 동기화          │"
    echo "  │    ✅ 시크릿 원본이 클러스터 밖에 격리                   │"
    echo "  │    ✅ 자동 로테이션 (refreshInterval)                    │"
    echo "  │    ⚠️  Vault 의존성 추가                                 │"
    echo "  │                                                         │"
    echo "  │  → 본 플랫폼: 두 방식을 상호보완적으로 결합             │"
    echo "  │    - 변경 드문 설정: Sealed Secrets (Git 관리)          │"
    echo "  │    - 자주 로테이션: External Secrets (Vault 관리)       │"
    echo "  └─────────────────────────────────────────────────────────┘"
    echo ""
}

# ── 9. 최종 검증 ─────────────────────────────────────────
final_verification() {
    step "Phase 3 최종 검증"

    echo "═══════════════════════════════════════════════════"
    echo "  Phase 3 완료 요약"
    echo "═══════════════════════════════════════════════════"

    echo ""
    echo "📌 Vault 상태:"
    kubectl get pods -n vault

    echo ""
    echo "📌 External Secrets Operator:"
    kubectl get pods -n external-secrets

    echo ""
    echo "📌 ClusterSecretStore:"
    kubectl get clustersecretstore

    echo ""
    echo "📌 ExternalSecret 리소스 (전체 환경):"
    kubectl get externalsecret -A

    echo ""
    echo "📌 현재 Secret 전체 현황:"
    echo ""
    echo "  [Sealed Secrets 관리]"
    for NS in dev staging prod; do
        COUNT=$(kubectl get secrets -n "$NS" -o name 2>/dev/null | grep "sealed" | wc -l)
        echo "    $NS: ${COUNT}개"
    done
    echo ""
    echo "  [External Secrets (Vault) 관리]"
    for NS in dev staging prod; do
        COUNT=$(kubectl get secrets -n "$NS" -o name 2>/dev/null | grep "vault" | wc -l)
        echo "    $NS: ${COUNT}개"
    done

    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  다음 단계:"
    echo "    Phase 4 → Gatekeeper 정책 (평문 Secret 차단)"
    echo "    Phase 5 → Reloader (시크릿 변경 시 자동 재시작)"
    echo "═══════════════════════════════════════════════════"
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  Phase 3: External Secrets Operator + Vault      ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    install_vault
    install_vault_cli
    bootstrap_vault
    install_eso
    configure_secret_store
    deploy_external_secrets
    auto_refresh_demo
    architecture_summary
    final_verification
}

main "$@"
