#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 1: 기반 환경 구축
# Kubernetes Native Secret Management Platform
# ============================================================

CLUSTER_NAME="secret-platform"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

# 색상 출력
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ── 사전 체크 ──────────────────────────────────────────────
check_prerequisites() {
    info "사전 요구사항 확인 중..."

    for cmd in docker kind kubectl helm; do
        if ! command -v "$cmd" &>/dev/null; then
            error "$cmd 가 설치되어 있지 않습니다. 설치 후 다시 실행하세요."
        fi
    done

    if ! docker info &>/dev/null; then
        error "Docker가 실행 중이 아닙니다. Docker Desktop을 시작하세요."
    fi

    info "모든 사전 요구사항 충족 ✓"
}

# ── 1. kind 클러스터 생성 ──────────────────────────────────
create_cluster() {
    info "kind 클러스터 생성 중: $CLUSTER_NAME"

    # 기존 클러스터가 있으면 스킵
    if kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
        warn "클러스터 '$CLUSTER_NAME' 이 이미 존재합니다. 스킵합니다."
        kubectl cluster-info --context "kind-${CLUSTER_NAME}"
        return 0
    fi

    kind create cluster --config "$PROJECT_ROOT/phase1/kind-config.yaml"

    # 컨텍스트 확인
    kubectl cluster-info --context "kind-${CLUSTER_NAME}"
    info "클러스터 생성 완료 ✓"
}

# ── 2. Helm 리포지토리 추가 ────────────────────────────────
setup_helm_repos() {
    info "Helm 리포지토리 추가 중..."

    declare -A repos=(
        ["jetstack"]="https://charts.jetstack.io"
        ["sealed-secrets"]="https://bitnami-labs.github.io/sealed-secrets"
        ["external-secrets"]="https://charts.external-secrets.io"
        ["stakater"]="https://stakater.github.io/stakater-charts"
        ["hashicorp"]="https://helm.releases.hashicorp.com"
        ["prometheus-community"]="https://prometheus-community.github.io/helm-charts"
        ["grafana"]="https://grafana.github.io/helm-charts"
        ["gatekeeper"]="https://open-policy-agent.github.io/gatekeeper/charts"
    )

    for name in "${!repos[@]}"; do
        if helm repo list 2>/dev/null | grep -q "^${name}"; then
            warn "Helm repo '$name' 이미 등록됨. 스킵."
        else
            helm repo add "$name" "${repos[$name]}"
            info "  추가: $name → ${repos[$name]}"
        fi
    done

    helm repo update
    info "Helm 리포지토리 설정 완료 ✓"
}

# ── 3. cert-manager 설치 ──────────────────────────────────
install_cert_manager() {
    info "cert-manager 설치 중..."

    if kubectl get namespace cert-manager &>/dev/null; then
        warn "cert-manager가 이미 설치되어 있습니다. 스킵."
        return 0
    fi

    helm install cert-manager jetstack/cert-manager \
        --namespace cert-manager \
        --create-namespace \
        --version v1.16.3 \
        --set crds.enabled=true \
        --wait --timeout 5m

    # cert-manager Pod 준비 대기
    kubectl wait --for=condition=Ready pods -l app.kubernetes.io/instance=cert-manager \
        -n cert-manager --timeout=120s

    info "cert-manager 설치 완료 ✓"
}

# ── 4. 네임스페이스 생성 ──────────────────────────────────
create_namespaces() {
    info "네임스페이스 생성 중..."

    kubectl apply -f "$PROJECT_ROOT/manifests/namespaces/namespaces.yaml"

    echo ""
    kubectl get namespaces -l secret-management --show-labels
    info "네임스페이스 생성 완료 ✓"
}

# ── 5. 샘플 앱 배포 ──────────────────────────────────────
deploy_sample_app() {
    info "샘플 앱 배포 중 (dev 네임스페이스)..."

    kubectl apply -f "$PROJECT_ROOT/manifests/sample-app/sample-app.yaml"

    # Deployment 준비 대기
    kubectl rollout status deployment/sample-app -n dev --timeout=120s

    echo ""
    info "── 시크릿 평문 노출 데모 ──"
    echo "  다음 명령으로 base64 디코딩만 하면 비밀번호가 바로 보입니다:"
    echo ""
    echo "  kubectl get secret sample-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' | base64 -d"
    echo ""
    warn "이것이 바로 이 프로젝트가 해결하려는 문제입니다!"
    echo ""

    info "샘플 앱: http://localhost:30080"
    info "샘플 앱 배포 완료 ✓"
}

# ── 6. 환경 검증 ──────────────────────────────────────────
verify_environment() {
    info "환경 검증 중..."

    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  Phase 1 환경 검증 결과"
    echo "═══════════════════════════════════════════════════"

    # 클러스터 노드
    echo ""
    echo "📌 클러스터 노드:"
    kubectl get nodes -o wide

    # 네임스페이스
    echo ""
    echo "📌 네임스페이스:"
    kubectl get ns -l secret-management

    # cert-manager
    echo ""
    echo "📌 cert-manager:"
    kubectl get pods -n cert-manager

    # 샘플 앱
    echo ""
    echo "📌 샘플 앱 (dev):"
    kubectl get pods,svc -n dev

    # 시크릿 존재 확인
    echo ""
    echo "📌 시크릿:"
    kubectl get secrets -n dev

    # 평문 노출 문제 시연
    echo ""
    echo "📌 [문제 시연] base64 디코딩으로 비밀번호 노출:"
    DB_PASS=$(kubectl get secret sample-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' | base64 -d)
    echo "  DB_PASSWORD = $DB_PASS"

    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  Phase 1 완료!"
    echo ""
    echo "  다음 단계:"
    echo "    Phase 2 → Sealed Secrets 설치 (GitOps 안전 커밋)"
    echo "    Phase 3 → External Secrets Operator (외부 저장소 연동)"
    echo "═══════════════════════════════════════════════════"
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  K8s Secret Management Platform - Phase 1 Setup ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    check_prerequisites
    create_cluster
    setup_helm_repos
    install_cert_manager
    create_namespaces
    deploy_sample_app
    verify_environment
}

main "$@"
