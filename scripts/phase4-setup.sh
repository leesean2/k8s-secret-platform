#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 4: OPA/Gatekeeper — 평문 시크릿 생성 차단 정책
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

# ── 1. Gatekeeper 설치 ───────────────────────────────────
install_gatekeeper() {
    step "Step 1: OPA/Gatekeeper 설치"

    if kubectl get pods -n gatekeeper-system 2>/dev/null | grep -q Running; then
        warn "Gatekeeper가 이미 실행 중입니다. 스킵."
        return 0
    fi

    helm install gatekeeper gatekeeper/gatekeeper \
        --namespace gatekeeper-system --create-namespace \
        --set replicas=1 \
        --set audit.replicas=1 \
        --set resources.requests.cpu=100m \
        --set resources.requests.memory=128Mi \
        --set resources.limits.cpu=250m \
        --set resources.limits.memory=256Mi \
        --wait --timeout 3m

    kubectl wait --for=condition=Ready pods \
        -l control-plane=controller-manager \
        -n gatekeeper-system --timeout=120s

    info "Gatekeeper 설치 완료 ✓"
}

# ── 2. Sync Config 적용 ─────────────────────────────────
apply_sync_config() {
    step "Step 2: Gatekeeper Sync Config (네임스페이스 캐시)"

    kubectl apply -f "$PROJECT_ROOT/manifests/gatekeeper/gatekeeper-sync-config.yaml"
    sleep 5

    info "Sync Config 적용 완료 ✓"
}

# ── 3. ConstraintTemplate 배포 ───────────────────────────
deploy_templates() {
    step "Step 3: ConstraintTemplate 배포 (3개)"

    for tpl in "$PROJECT_ROOT"/manifests/gatekeeper/templates/*.yaml; do
        NAME=$(basename "$tpl" .yaml)
        info "ConstraintTemplate 적용: $NAME"
        kubectl apply -f "$tpl"
    done

    # CRD 생성 대기
    info "Template CRD 생성 대기 중..."
    sleep 10

    echo ""
    info "등록된 ConstraintTemplate:"
    kubectl get constrainttemplates
}

# ── 4. Constraint 배포 ───────────────────────────────────
deploy_constraints() {
    step "Step 4: Constraint 배포 (정책 활성화)"

    kubectl apply -f "$PROJECT_ROOT/manifests/gatekeeper/constraints/constraints.yaml"

    sleep 5

    echo ""
    info "활성화된 Constraint:"
    kubectl get constraints
}

# ── 5. 정책 위반 테스트: 평문 Secret 생성 시도 ──────────
test_plain_secret_blocked() {
    step "Step 5: 정책 테스트 — 평문 Secret 생성 차단"

    info "테스트 1: 어노테이션/라벨 없는 평문 Secret 생성 시도..."
    echo ""

    # 평문 Secret 생성 시도 (거부되어야 함)
    if kubectl create secret generic test-plain-secret \
        --namespace=dev \
        --from-literal=password='insecure123' \
        2>&1; then
        warn "⚠️ Secret이 생성되었습니다 — 정책이 제대로 적용되지 않았을 수 있습니다."
        kubectl delete secret test-plain-secret -n dev --ignore-not-found
    else
        echo ""
        info "✅ 평문 Secret 생성이 정상적으로 거부되었습니다!"
    fi
}

# ── 6. 정책 통과 테스트: 관리 도구 시크릿 ────────────────
test_managed_secret_allowed() {
    step "Step 6: 정책 테스트 — 관리 도구 Secret 통과 확인"

    info "테스트 2: Sealed Secrets 어노테이션이 있는 Secret..."
    cat <<'EOF' | kubectl apply -f - && info "✅ Sealed Secrets 관리 Secret → 통과!" || warn "❌ 거부됨"
apiVersion: v1
kind: Secret
metadata:
  name: test-sealed-managed
  namespace: dev
  annotations:
    sealedsecrets.bitnami.com/managed: "true"
type: Opaque
data:
  test: dGVzdA==
EOF

    echo ""
    info "테스트 3: External Secrets 라벨이 있는 Secret..."
    cat <<'EOF' | kubectl apply -f - && info "✅ ESO 관리 Secret → 통과!" || warn "❌ 거부됨"
apiVersion: v1
kind: Secret
metadata:
  name: test-eso-managed
  namespace: dev
  labels:
    reconcile.external-secrets.io/created-by: "vault-db-credentials"
type: Opaque
data:
  test: dGVzdA==
EOF

    # 테스트 시크릿 정리
    kubectl delete secret test-sealed-managed test-eso-managed -n dev --ignore-not-found 2>/dev/null
    info "테스트 시크릿 정리 완료"
}

# ── 7. 취약 시크릿 경고 테스트 ───────────────────────────
test_weak_secret_warning() {
    step "Step 7: 정책 테스트 — 취약 시크릿 경고"

    info "테스트 4: 짧은(8자 미만) 비밀번호로 Secret 생성..."
    echo ""

    # Sealed Secrets 어노테이션은 있지만 값이 짧은 경우 → 경고 발생
    cat <<'EOF' | kubectl apply -f - 2>&1
apiVersion: v1
kind: Secret
metadata:
  name: test-weak-password
  namespace: dev
  annotations:
    sealedsecrets.bitnami.com/managed: "true"
type: Opaque
data:
  # "abc" = 3자 → 8자 미만 경고
  password: YWJj
EOF

    echo ""
    info "위 결과에 Warning이 포함되어 있으면 정책이 정상 동작하는 것입니다."
    info "(enforcementAction: warn이므로 생성은 허용되지만 경고 출력)"

    kubectl delete secret test-weak-password -n dev --ignore-not-found 2>/dev/null
}

# ── 8. 감사(Audit) 결과 확인 ─────────────────────────────
check_audit() {
    step "Step 8: Gatekeeper 감사(Audit) 결과"

    info "기존 리소스에 대한 감사 위반 확인..."
    echo ""

    # Constraint별 위반 수 확인
    echo "  [require-secret-manager]"
    kubectl get K8sRequireSecretManager require-secret-manager \
        -o jsonpath='{.status.totalViolations}' 2>/dev/null
    echo " 건의 기존 위반 발견"

    VIOLATIONS=$(kubectl get K8sRequireSecretManager require-secret-manager \
        -o jsonpath='{.status.violations}' 2>/dev/null)
    if [ -n "$VIOLATIONS" ] && [ "$VIOLATIONS" != "null" ]; then
        echo ""
        echo "  위반 상세:"
        kubectl get K8sRequireSecretManager require-secret-manager \
            -o jsonpath='{range .status.violations[*]}    - {.namespace}/{.name}: {.message}{"\n"}{end}' 2>/dev/null
    fi

    echo ""
    echo "  [block-weak-secrets]"
    kubectl get K8sBlockPlainSecretPatterns block-weak-secrets \
        -o jsonpath='{.status.totalViolations}' 2>/dev/null
    echo " 건의 기존 위반 발견"
}

# ── 9. 최종 검증 ─────────────────────────────────────────
final_verification() {
    step "Phase 4 최종 검증"

    echo "═══════════════════════════════════════════════════"
    echo "  Phase 4 완료 요약"
    echo "═══════════════════════════════════════════════════"

    echo ""
    echo "📌 Gatekeeper 상태:"
    kubectl get pods -n gatekeeper-system

    echo ""
    echo "📌 ConstraintTemplate (정책 틀):"
    kubectl get constrainttemplates

    echo ""
    echo "📌 Constraint (활성 정책):"
    kubectl get constraints

    echo ""
    echo "📌 정책 동작 요약:"
    echo "  ✅ 평문 Secret (어노테이션 없음) → deny (차단)"
    echo "  ✅ Sealed Secrets 관리 Secret    → allow (통과)"
    echo "  ✅ ESO 관리 Secret               → allow (통과)"
    echo "  ⚠️  짧은 비밀번호 Secret          → warn (경고)"
    echo ""
    echo "📌 정책 단계적 적용 가이드:"
    echo "  1. dryrun → 기존 위반 파악 (감사 로그만)"
    echo "  2. warn   → 위반 시 경고 출력 (생성은 허용)"
    echo "  3. deny   → 위반 시 생성 차단"
    echo ""
    echo "  현재 설정: require-secret-manager = deny"
    echo "             block-weak-secrets     = warn"

    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  다음 단계:"
    echo "    Phase 5 → Reloader (시크릿 변경 시 자동 재시작)"
    echo "═══════════════════════════════════════════════════"
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  Phase 4: OPA/Gatekeeper — 평문 시크릿 차단 정책 ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    install_gatekeeper
    apply_sync_config
    deploy_templates
    deploy_constraints
    test_plain_secret_blocked
    test_managed_secret_allowed
    test_weak_secret_warning
    check_audit
    final_verification
}

main "$@"
