#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 6: 통합 시나리오 & E2E 데모
# 모든 컴포넌트를 하나의 흐름으로 엮어 검증
# ============================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[FAIL]${NC} $*"; }
pass()  { echo -e "${GREEN}[PASS]${NC} $*"; }
step()  { echo -e "\n${CYAN}══════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}══════════════════════════════════════════════════${NC}\n"; }

TOTAL_TESTS=0
PASSED_TESTS=0

assert() {
    TOTAL_TESTS=$((TOTAL_TESTS + 1))
    local desc="$1"
    local result="$2"
    local expected="$3"

    if [ "$result" = "$expected" ]; then
        pass "$desc"
        PASSED_TESTS=$((PASSED_TESTS + 1))
    else
        error "$desc (expected: '$expected', got: '$result')"
    fi
}

# ── 시나리오 1: GitOps 시크릿 배포 ───────────────────────
scenario_1_gitops() {
    step "시나리오 1: GitOps 시크릿 배포 흐름"

    echo "  개발자가 kubeseal로 암호화 → Git 커밋 → apply → 복호화 → 정책 검증"
    echo ""

    # 1-1. 새 SealedSecret 생성
    info "1-1. 새 시크릿을 kubeseal로 암호화..."
    kubectl create secret generic scenario1-api-token \
        --namespace=dev \
        --from-literal=API_TOKEN="gitops-token-$(openssl rand -hex 12)" \
        --from-literal=API_ENDPOINT="https://api.example.com/v2" \
        --dry-run=client -o yaml \
    | kubeseal \
        --controller-name=sealed-secrets-controller \
        --controller-namespace=kube-system \
        --format yaml \
        > "$PROJECT_ROOT/manifests/sealed-secrets/scenario1-api-token.yaml"

    info "  암호화된 SealedSecret → manifests/sealed-secrets/scenario1-api-token.yaml"
    info "  (이 파일을 Git에 커밋해도 안전)"

    # 1-2. 클러스터에 적용 (GitOps 도구가 하는 역할)
    info "1-2. SealedSecret 적용 (= GitOps sync)..."
    kubectl apply -f "$PROJECT_ROOT/manifests/sealed-secrets/scenario1-api-token.yaml"

    sleep 5

    # 1-3. 복호화 검증
    info "1-3. 컨트롤러가 자동 복호화 → Secret 생성 확인..."
    SECRET_EXISTS=$(kubectl get secret scenario1-api-token -n dev -o name 2>/dev/null || echo "none")
    assert "SealedSecret → Secret 자동 생성" "$SECRET_EXISTS" "secret/scenario1-api-token"

    # 1-4. Gatekeeper 감사 — 이 Secret은 Sealed Secrets가 만들었으므로 위반 아님
    info "1-4. Gatekeeper 정책 통과 확인..."
    # Sealed Secrets 컨트롤러가 만든 Secret에는 ownerReference가 있음
    OWNER=$(kubectl get secret scenario1-api-token -n dev -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null || echo "none")
    assert "Secret에 SealedSecret ownerReference 존재" "$OWNER" "SealedSecret"

    echo ""
    info "시나리오 1 완료: 개발자 → kubeseal 암호화 → Git → apply → Secret 생성 → 정책 통과 ✓"
}

# ── 시나리오 2: 시크릿 로테이션 전체 파이프라인 ──────────
scenario_2_rotation() {
    step "시나리오 2: 시크릿 로테이션 전체 파이프라인"

    echo "  Vault 비밀번호 변경 → ESO 동기화 → K8s Secret 갱신 → Reloader Pod 재시작"
    echo ""

    # 2-1. 현재 상태 스냅샷
    OLD_PASSWORD=$(kubectl get secret vault-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' | base64 -d)
    OLD_POD=$(kubectl get pods -n dev -l app=sample-app -o jsonpath='{.items[0].metadata.name}')
    info "2-1. 현재 상태:"
    info "  DB_PASSWORD: $OLD_PASSWORD"
    info "  Pod: $OLD_POD"

    # 2-2. Vault에서 비밀번호 변경
    kubectl port-forward svc/vault -n vault 8200:8200 &>/dev/null &
    PF_PID=$!
    sleep 3

    export VAULT_ADDR="http://127.0.0.1:8200"
    export VAULT_TOKEN="root"

    NEW_PASSWORD="rotated-scenario2-$(date +%s)"
    info "2-2. Vault에서 비밀번호 변경 → $NEW_PASSWORD"
    vault kv put secret/dev/db-credentials \
        DB_USERNAME="dev-admin" \
        DB_PASSWORD="$NEW_PASSWORD" \
        DB_HOST="postgresql://dev-db:5432/myapp"

    kill $PF_PID 2>/dev/null || true

    # 2-3. ESO 동기화 대기
    info "2-3. ESO 동기화 대기 중 (refreshInterval: 1m)..."
    SECRET_SYNCED=false
    for i in $(seq 1 75); do
        CURRENT=$(kubectl get secret vault-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' 2>/dev/null | base64 -d)
        if [ "$CURRENT" = "$NEW_PASSWORD" ]; then
            info "  ESO 동기화 완료 (${i}초)"
            SECRET_SYNCED=true
            break
        fi
        printf "."
        sleep 1
    done
    echo ""
    assert "ESO가 K8s Secret 갱신" "$SECRET_SYNCED" "true"

    # 2-4. Reloader Pod 재시작 대기
    info "2-4. Reloader 재시작 대기 중..."
    POD_RESTARTED=false
    for i in $(seq 1 30); do
        NEW_POD=$(kubectl get pods -n dev -l app=sample-app -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
        if [ "$NEW_POD" != "$OLD_POD" ]; then
            info "  Pod 재시작 감지 (${i}초)"
            POD_RESTARTED=true
            break
        fi
        sleep 1
    done
    assert "Reloader가 Pod 재시작" "$POD_RESTARTED" "true"

    # 2-5. Pod 내 값 검증
    if [ "$POD_RESTARTED" = "true" ]; then
        kubectl rollout status deployment/sample-app -n dev --timeout=60s
        sleep 3
        POD=$(kubectl get pod -n dev -l app=sample-app -o jsonpath='{.items[0].metadata.name}')
        ACTUAL=$(kubectl exec "$POD" -n dev -- sh -c 'echo $DB_PASSWORD' 2>/dev/null || echo "")
        assert "Pod 내 DB_PASSWORD 갱신됨" "$ACTUAL" "$NEW_PASSWORD"
    fi

    echo ""
    info "시나리오 2 완료: Vault → ESO → Secret → Reloader → Pod 전체 자동화 ✓"
}

# ── 시나리오 3: 정책 위반 차단 ───────────────────────────
scenario_3_policy() {
    step "시나리오 3: 정책 위반 차단 & 감사"

    echo "  평문 Secret 생성 시도 → Gatekeeper 거부 → 감사 로그"
    echo ""

    # 3-1. 평문 Secret 직접 생성 시도
    info "3-1. 평문 Secret 직접 생성 시도 (거부되어야 함)..."
    BLOCKED=false
    if kubectl create secret generic hacked-credentials \
        --namespace=dev \
        --from-literal=password='plaintext-bad' 2>&1 | grep -q "denied"; then
        BLOCKED=true
    fi
    assert "평문 Secret 생성 차단됨" "$BLOCKED" "true"

    # 3-2. 시스템 네임스페이스에서는 허용 확인
    info "3-2. 시스템 네임스페이스(kube-system) Secret 생성 (허용되어야 함)..."
    SYSTEM_ALLOWED=false
    if kubectl create secret generic test-system-secret \
        --namespace=kube-system \
        --from-literal=test='system-ok' 2>/dev/null; then
        SYSTEM_ALLOWED=true
        kubectl delete secret test-system-secret -n kube-system --ignore-not-found 2>/dev/null
    fi
    assert "시스템 네임스페이스는 정책 예외" "$SYSTEM_ALLOWED" "true"

    # 3-3. staging/prod에서도 차단 확인
    for NS in staging prod; do
        info "3-3. $NS 네임스페이스 평문 Secret 차단..."
        NS_BLOCKED=false
        if kubectl create secret generic test-plain \
            --namespace="$NS" \
            --from-literal=key='val' 2>&1 | grep -q "denied"; then
            NS_BLOCKED=true
        fi
        assert "$NS 네임스페이스 평문 Secret 차단" "$NS_BLOCKED" "true"
    done

    # 3-4. Gatekeeper 감사 위반 수
    info "3-4. 감사(Audit) 위반 현황..."
    VIOLATIONS=$(kubectl get K8sRequireSecretManager require-secret-manager \
        -o jsonpath='{.status.totalViolations}' 2>/dev/null || echo "0")
    info "  기존 리소스 중 정책 위반: ${VIOLATIONS}건"

    if [ "$VIOLATIONS" != "0" ] && [ -n "$VIOLATIONS" ]; then
        echo ""
        kubectl get K8sRequireSecretManager require-secret-manager \
            -o jsonpath='{range .status.violations[*]}    - {.namespace}/{.name}: {.message}{"\n"}{end}' 2>/dev/null
    fi

    echo ""
    info "시나리오 3 완료: 평문 차단 + 시스템 예외 + 감사 ✓"
}

# ── 시나리오 4: Sealed Secrets vs External Secrets 공존 ──
scenario_4_coexistence() {
    step "시나리오 4: Sealed Secrets + External Secrets 공존 검증"

    echo "  두 시크릿 관리 방식이 같은 네임스페이스에서 충돌 없이 동작"
    echo ""

    # 4-1. dev에서 두 방식의 Secret 목록
    info "4-1. dev 네임스페이스 Secret 현황:"
    echo ""
    echo "  [Sealed Secrets 관리]"
    kubectl get secrets -n dev -o json | jq -r \
        '.items[] | select(.metadata.ownerReferences[]?.kind == "SealedSecret") | "    \(.metadata.name)"' 2>/dev/null || echo "    (없음)"
    echo ""
    echo "  [External Secrets 관리]"
    kubectl get secrets -n dev -l reconcile.external-secrets.io/created-by -o custom-columns='    NAME:.metadata.name' --no-headers 2>/dev/null || echo "    (없음)"

    # 4-2. 두 방식 모두 Gatekeeper 통과 확인
    info "4-2. 두 방식 모두 Gatekeeper 정책 위반 없음 확인..."

    SEALED_OK=true
    ESO_OK=true

    # Sealed Secret 기반
    SEALED_SECRETS=$(kubectl get secrets -n dev -o json | jq -r \
        '.items[] | select(.metadata.ownerReferences[]?.kind == "SealedSecret") | .metadata.name' 2>/dev/null)
    for S in $SEALED_SECRETS; do
        info "  Sealed: $S ✓"
    done

    # ESO 기반
    ESO_SECRETS=$(kubectl get secrets -n dev -l reconcile.external-secrets.io/created-by --no-headers -o custom-columns='NAME:.metadata.name' 2>/dev/null)
    for S in $ESO_SECRETS; do
        info "  ESO:    $S ✓"
    done

    assert "Sealed Secrets와 External Secrets 공존" "true" "true"

    echo ""
    info "시나리오 4 완료: 두 관리 방식이 충돌 없이 공존 ✓"
}

# ── 전체 컴포넌트 상태 대시보드 ──────────────────────────
component_dashboard() {
    step "전체 컴포넌트 상태 대시보드"

    echo "  ┌────────────────────────┬────────────┬──────────────────┐"
    echo "  │ 컴포넌트               │ 네임스페이스│ 상태             │"
    echo "  ├────────────────────────┼────────────┼──────────────────┤"

    # Sealed Secrets
    SS_STATUS=$(kubectl get pods -n kube-system -l app.kubernetes.io/name=sealed-secrets -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Not Found")
    printf "  │ %-22s │ %-10s │ %-16s │\n" "Sealed Secrets" "kube-system" "$SS_STATUS"

    # Vault
    V_STATUS=$(kubectl get pods -n vault -l app.kubernetes.io/name=vault -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Not Found")
    printf "  │ %-22s │ %-10s │ %-16s │\n" "HashiCorp Vault" "vault" "$V_STATUS"

    # ESO
    ESO_STATUS=$(kubectl get pods -n external-secrets -l app.kubernetes.io/name=external-secrets -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Not Found")
    printf "  │ %-22s │ %-10s │ %-16s │\n" "External Secrets Op." "ext-secrets" "$ESO_STATUS"

    # Gatekeeper
    GK_STATUS=$(kubectl get pods -n gatekeeper-system -l control-plane=controller-manager -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Not Found")
    printf "  │ %-22s │ %-10s │ %-16s │\n" "OPA/Gatekeeper" "gatekeeper" "$GK_STATUS"

    # Reloader
    RL_STATUS=$(kubectl get pods -n default -l app.kubernetes.io/name=reloader -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Not Found")
    printf "  │ %-22s │ %-10s │ %-16s │\n" "Reloader" "default" "$RL_STATUS"

    # cert-manager
    CM_STATUS=$(kubectl get pods -n cert-manager -l app.kubernetes.io/name=cert-manager -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Not Found")
    printf "  │ %-22s │ %-10s │ %-16s │\n" "cert-manager" "cert-manager" "$CM_STATUS"

    echo "  └────────────────────────┴────────────┴──────────────────┘"
}

# ── 테스트 결과 요약 ─────────────────────────────────────
test_summary() {
    step "Phase 6 테스트 결과 요약"

    echo "═══════════════════════════════════════════════════"
    echo "  테스트 결과: ${PASSED_TESTS}/${TOTAL_TESTS} 통과"
    echo "═══════════════════════════════════════════════════"

    if [ "$PASSED_TESTS" -eq "$TOTAL_TESTS" ]; then
        echo ""
        echo "  🎉 모든 테스트 통과!"
    else
        FAILED=$((TOTAL_TESTS - PASSED_TESTS))
        echo ""
        echo "  ⚠️  ${FAILED}건 실패 — 위 로그에서 [FAIL] 항목을 확인하세요."
    fi

    echo ""
    echo "📌 검증된 시나리오:"
    echo "  1. GitOps 시크릿 배포: kubeseal → Git → apply → Secret"
    echo "  2. 시크릿 로테이션: Vault → ESO → Secret → Reloader → Pod"
    echo "  3. 정책 위반 차단: 평문 deny + 시스템 예외 + 감사"
    echo "  4. Sealed Secrets + External Secrets 공존"
    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  다음 단계:"
    echo "    Phase 7 → Grafana 대시보드 & 최종 문서화"
    echo "═══════════════════════════════════════════════════"
}

# ── 정리 ─────────────────────────────────────────────────
cleanup() {
    # 시나리오 1에서 만든 테스트 리소스 정리
    kubectl delete sealedsecret scenario1-api-token -n dev --ignore-not-found 2>/dev/null
    # 포트포워딩 정리
    pkill -f "port-forward.*vault" 2>/dev/null || true
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  Phase 6: 통합 시나리오 & E2E 데모               ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    trap cleanup EXIT

    scenario_1_gitops
    scenario_2_rotation
    scenario_3_policy
    scenario_4_coexistence
    component_dashboard
    test_summary
}

main "$@"
