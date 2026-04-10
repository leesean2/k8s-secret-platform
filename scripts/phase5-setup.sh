#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 5: Reloader — 시크릿 변경 시 자동 재시작
# ============================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
step()  { echo -e "\n${CYAN}══════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}══════════════════════════════════════════════════${NC}\n"; }

# ── 1. Reloader 설치 ─────────────────────────────────────
install_reloader() {
    step "Step 1: Stakater Reloader 설치"

    if kubectl get deployment -n default 2>/dev/null | grep -q reloader; then
        warn "Reloader가 이미 설치되어 있습니다. 스킵."
        return 0
    fi

    helm install reloader stakater/reloader \
        --namespace default \
        --set reloader.watchGlobally=true \
        --set resources.requests.cpu=50m \
        --set resources.requests.memory=64Mi \
        --set resources.limits.cpu=100m \
        --set resources.limits.memory=128Mi \
        --wait --timeout 3m

    kubectl wait --for=condition=Ready pods \
        -l app.kubernetes.io/name=reloader \
        -n default --timeout=120s

    info "Reloader 설치 완료 ✓"
}

# ── 2. 샘플 앱 어노테이션 확인 ──────────────────────────
verify_annotation() {
    step "Step 2: 샘플 앱 Reloader 어노테이션 확인"

    ANNOTATION=$(kubectl get deployment sample-app -n dev \
        -o jsonpath='{.metadata.annotations.reloader\.stakater\.com/auto}' 2>/dev/null)

    if [ "$ANNOTATION" = "true" ]; then
        info "✅ sample-app에 reloader.stakater.com/auto: \"true\" 확인"
    else
        info "어노테이션 추가 중..."
        kubectl patch deployment sample-app -n dev \
            -p '{"metadata":{"annotations":{"reloader.stakater.com/auto":"true"}}}'
        info "어노테이션 추가 완료"
    fi

    echo ""
    info "현재 Pod 상태 (재시작 전):"
    kubectl get pods -n dev -l app=sample-app -o custom-columns='NAME:.metadata.name,READY:.status.containerStatuses[0].ready,STARTED:.status.startTime'
}

# ── 3. 자동 재시작 데모 (Vault → ESO → Reloader) ────────
auto_restart_demo() {
    step "Step 3: E2E 자동 재시작 데모"

    info "시나리오: Vault에서 비밀번호 변경 → ESO 동기화 → Reloader가 Pod 재시작"
    echo ""

    # 현재 Pod 이름 기록
    OLD_PODS=$(kubectl get pods -n dev -l app=sample-app -o jsonpath='{.items[*].metadata.name}')
    info "현재 Pod: $OLD_PODS"

    # 샘플 앱이 vault-db-credentials를 참조하도록 전환
    info "샘플 앱 Secret 참조를 vault-db-credentials로 변경..."
    kubectl patch deployment sample-app -n dev --type='json' -p='[
        {"op": "replace", "path": "/spec/template/spec/containers/0/env/0/valueFrom/secretKeyRef/name", "value": "vault-db-credentials"},
        {"op": "replace", "path": "/spec/template/spec/containers/0/env/1/valueFrom/secretKeyRef/name", "value": "vault-db-credentials"},
        {"op": "replace", "path": "/spec/template/spec/containers/0/env/2/valueFrom/secretKeyRef/name", "value": "vault-db-credentials"}
    ]'

    kubectl rollout status deployment/sample-app -n dev --timeout=60s

    # 패치 후 새 Pod 이름 기록
    sleep 5
    OLD_PODS=$(kubectl get pods -n dev -l app=sample-app -o jsonpath='{.items[*].metadata.name}')
    info "패치 후 Pod: $OLD_PODS"

    # Vault에서 비밀번호 변경
    kubectl port-forward svc/vault -n vault 8200:8200 &>/dev/null &
    PF_PID=$!
    sleep 3

    export VAULT_ADDR="http://127.0.0.1:8200"
    export VAULT_TOKEN="root"

    NEW_PASSWORD="reloader-demo-$(date +%s)"
    info "Vault에서 비밀번호 변경 → $NEW_PASSWORD"

    vault kv put secret/dev/db-credentials \
        DB_USERNAME="dev-admin" \
        DB_PASSWORD="$NEW_PASSWORD" \
        DB_HOST="postgresql://dev-db:5432/myapp"

    kill $PF_PID 2>/dev/null || true

    # ESO 동기화 대기 (refreshInterval: 1m) + Reloader 감지 대기
    info "ESO 동기화 + Reloader 재시작 대기 중... (최대 90초)"
    for i in $(seq 1 90); do
        NEW_PODS=$(kubectl get pods -n dev -l app=sample-app -o jsonpath='{.items[*].metadata.name}')
        if [ "$NEW_PODS" != "$OLD_PODS" ]; then
            echo ""
            info "✅ Pod가 재시작되었습니다! (${i}초 소요)"
            info "  이전 Pod: $OLD_PODS"
            info "  새 Pod:   $NEW_PODS"

            # 새 Pod 준비 대기
            kubectl rollout status deployment/sample-app -n dev --timeout=60s

            # 새 비밀번호 확인
            sleep 3
            POD=$(kubectl get pod -n dev -l app=sample-app -o jsonpath='{.items[0].metadata.name}')
            ACTUAL=$(kubectl exec "$POD" -n dev -- sh -c 'echo $DB_PASSWORD' 2>/dev/null || echo "확인 불가")
            info "  Pod 내 DB_PASSWORD: $ACTUAL"

            if [ "$ACTUAL" = "$NEW_PASSWORD" ]; then
                info "✅ 완전 자동 파이프라인 검증 성공!"
                info "  Vault 변경 → ESO 동기화 → Reloader 재시작 → Pod에 새 값 반영"
            fi
            return 0
        fi
        printf "."
        sleep 1
    done

    echo ""
    warn "타임아웃 — Reloader 로그를 확인하세요:"
    kubectl logs -n default -l app.kubernetes.io/name=reloader --tail=20
}

# ── 4. 최종 검증 ─────────────────────────────────────────
final_verification() {
    step "Phase 5 최종 검증"

    echo "═══════════════════════════════════════════════════"
    echo "  Phase 5 완료 요약"
    echo "═══════════════════════════════════════════════════"

    echo ""
    echo "📌 Reloader 상태:"
    kubectl get pods -n default -l app.kubernetes.io/name=reloader

    echo ""
    echo "📌 샘플 앱 상태:"
    kubectl get pods -n dev -l app=sample-app

    echo ""
    echo "📌 완전 자동화 파이프라인:"
    echo ""
    echo "  ┌──────────┐    ┌──────┐    ┌──────────┐    ┌──────────┐"
    echo "  │  Vault   │───▶│ ESO  │───▶│ K8s      │───▶│ Reloader │"
    echo "  │ 비밀번호 │    │ 동기화│    │ Secret   │    │ Pod      │"
    echo "  │ 변경     │    │      │    │ 갱신     │    │ 재시작   │"
    echo "  └──────────┘    └──────┘    └──────────┘    └──────────┘"
    echo ""

    echo "═══════════════════════════════════════════════════"
    echo "  다음 단계:"
    echo "    Phase 6 → 통합 시나리오 & E2E 데모"
    echo "    Phase 7 → Grafana 대시보드 & 문서화"
    echo "═══════════════════════════════════════════════════"
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  Phase 5: Reloader — 시크릿 변경 자동 재시작     ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    install_reloader
    verify_annotation
    auto_restart_demo
    final_verification
}

main "$@"
