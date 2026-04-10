#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 2: Sealed Secrets - GitOps 안전 시크릿 커밋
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

# ── 1. kubeseal CLI 설치 ──────────────────────────────────
install_kubeseal_cli() {
    step "Step 1: kubeseal CLI 설치"

    if command -v kubeseal &>/dev/null; then
        warn "kubeseal이 이미 설치되어 있습니다: $(kubeseal --version)"
        return 0
    fi

    info "kubeseal CLI 다운로드 중..."
    KUBESEAL_VERSION="0.27.3"
    wget -q "https://github.com/bitnami-labs/sealed-secrets/releases/download/v${KUBESEAL_VERSION}/kubeseal-${KUBESEAL_VERSION}-linux-amd64.tar.gz" \
        -O /tmp/kubeseal.tar.gz

    tar -xzf /tmp/kubeseal.tar.gz -C /tmp kubeseal
    sudo install -m 755 /tmp/kubeseal /usr/local/bin/kubeseal
    rm -f /tmp/kubeseal.tar.gz /tmp/kubeseal

    info "kubeseal 설치 완료: $(kubeseal --version)"
}

# ── 2. Sealed Secrets 컨트롤러 설치 ───────────────────────
install_sealed_secrets_controller() {
    step "Step 2: Sealed Secrets 컨트롤러 Helm 설치"

    if kubectl get deployment sealed-secrets-controller -n kube-system &>/dev/null; then
        warn "Sealed Secrets 컨트롤러가 이미 설치되어 있습니다. 스킵."
        return 0
    fi

    helm install sealed-secrets sealed-secrets/sealed-secrets \
        --namespace kube-system \
        --version 2.16.2 \
        --set fullnameOverride=sealed-secrets-controller \
        --wait --timeout 3m

    # 컨트롤러 준비 대기
    kubectl wait --for=condition=Ready pods \
        -l app.kubernetes.io/name=sealed-secrets \
        -n kube-system --timeout=120s

    info "Sealed Secrets 컨트롤러 설치 완료 ✓"

    # 공개키 추출 (팀원 공유용)
    kubeseal --fetch-cert \
        --controller-name=sealed-secrets-controller \
        --controller-namespace=kube-system \
        > "$PROJECT_ROOT/phase2/sealed-secrets-pub-cert.pem"

    info "공개 인증서 저장됨: phase2/sealed-secrets-pub-cert.pem"
    info "  → 이 파일을 Git에 커밋하면 팀원도 오프라인에서 SealedSecret 생성 가능"
}

# ── 3. SealedSecret 생성 (dev 네임스페이스) ────────────────
create_sealed_secret_dev() {
    step "Step 3: SealedSecret 생성 (dev 네임스페이스)"

    info "일반 Secret → SealedSecret 변환 중..."

    # 먼저 일반 Secret YAML 생성 (dry-run, 클러스터에 적용 안 함)
    kubectl create secret generic sample-db-credentials-sealed \
        --namespace=dev \
        --from-literal=DB_USERNAME=admin \
        --from-literal=DB_PASSWORD='sealed-super-secret-456' \
        --from-literal=DB_HOST='postgresql://db-host:5432/myapp' \
        --dry-run=client -o yaml \
        > /tmp/secret-plain.yaml

    info "[비교] 평문 Secret YAML (Git에 커밋하면 안 됨):"
    echo "---"
    cat /tmp/secret-plain.yaml
    echo "---"

    # kubeseal로 암호화
    kubeseal \
        --controller-name=sealed-secrets-controller \
        --controller-namespace=kube-system \
        --format yaml \
        < /tmp/secret-plain.yaml \
        > "$PROJECT_ROOT/manifests/sealed-secrets/dev-db-credentials.yaml"

    rm -f /tmp/secret-plain.yaml

    info "[비교] SealedSecret YAML (Git에 안전하게 커밋 가능):"
    echo "---"
    cat "$PROJECT_ROOT/manifests/sealed-secrets/dev-db-credentials.yaml"
    echo "---"

    info "SealedSecret 파일 저장됨: manifests/sealed-secrets/dev-db-credentials.yaml"
}

# ── 4. SealedSecret 적용 및 복호화 검증 ───────────────────
apply_and_verify() {
    step "Step 4: SealedSecret 적용 → 자동 복호화 검증"

    info "SealedSecret 리소스를 클러스터에 적용..."
    kubectl apply -f "$PROJECT_ROOT/manifests/sealed-secrets/dev-db-credentials.yaml"

    # 컨트롤러가 복호화하여 실제 Secret을 생성할 때까지 대기
    info "컨트롤러가 복호화 중... (최대 30초 대기)"
    for i in $(seq 1 30); do
        if kubectl get secret sample-db-credentials-sealed -n dev &>/dev/null; then
            info "Secret 자동 생성 확인! (${i}초)"
            break
        fi
        sleep 1
    done

    if ! kubectl get secret sample-db-credentials-sealed -n dev &>/dev/null; then
        error "Secret이 생성되지 않았습니다. 컨트롤러 로그를 확인하세요."
    fi

    echo ""
    info "── 복호화 검증 ──"
    echo ""
    echo "  원본 비밀번호:  sealed-super-secret-456"
    DECODED=$(kubectl get secret sample-db-credentials-sealed -n dev \
        -o jsonpath='{.data.DB_PASSWORD}' | base64 -d)
    echo "  복호화 결과:    $DECODED"

    if [ "$DECODED" = "sealed-super-secret-456" ]; then
        info "✅ 복호화 정상 — SealedSecret → Secret 변환 성공!"
    else
        error "❌ 복호화 불일치!"
    fi
}

# ── 5. staging/prod용 SealedSecret 추가 생성 ──────────────
create_multi_env_secrets() {
    step "Step 5: staging/prod 환경 SealedSecret 생성"

    for ENV in staging prod; do
        info "$ENV 환경 SealedSecret 생성 중..."

        kubectl create secret generic sample-db-credentials-sealed \
            --namespace="$ENV" \
            --from-literal=DB_USERNAME="${ENV}-db-user" \
            --from-literal=DB_PASSWORD="${ENV}-password-$(openssl rand -hex 8)" \
            --from-literal=DB_HOST="postgresql://${ENV}-db:5432/myapp" \
            --dry-run=client -o yaml \
        | kubeseal \
            --controller-name=sealed-secrets-controller \
            --controller-namespace=kube-system \
            --format yaml \
            > "$PROJECT_ROOT/manifests/sealed-secrets/${ENV}-db-credentials.yaml"

        kubectl apply -f "$PROJECT_ROOT/manifests/sealed-secrets/${ENV}-db-credentials.yaml"
        info "$ENV SealedSecret 적용 완료"
    done

    # 모든 환경의 Secret 확인
    echo ""
    info "── 전체 환경 Secret 현황 ──"
    for NS in dev staging prod; do
        echo ""
        echo "  [$NS]"
        kubectl get secrets -n "$NS" --field-selector type=Opaque -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp'
    done
}

# ── 6. 샘플 앱을 SealedSecret 기반으로 전환 ──────────────
switch_sample_app() {
    step "Step 6: 샘플 앱을 SealedSecret 기반으로 전환"

    info "기존 평문 Secret 삭제..."
    kubectl delete secret sample-db-credentials -n dev --ignore-not-found

    info "Deployment의 Secret 참조를 sealed 버전으로 변경..."
    kubectl patch deployment sample-app -n dev --type='json' -p='[
        {"op": "replace", "path": "/spec/template/spec/containers/0/env/0/valueFrom/secretKeyRef/name", "value": "sample-db-credentials-sealed"},
        {"op": "replace", "path": "/spec/template/spec/containers/0/env/1/valueFrom/secretKeyRef/name", "value": "sample-db-credentials-sealed"},
        {"op": "replace", "path": "/spec/template/spec/containers/0/env/2/valueFrom/secretKeyRef/name", "value": "sample-db-credentials-sealed"}
    ]'

    kubectl rollout status deployment/sample-app -n dev --timeout=120s

    # 검증
    POD=$(kubectl get pod -n dev -l app=sample-app -o jsonpath='{.items[0].metadata.name}')
    DB_PASS=$(kubectl exec "$POD" -n dev -- env | grep DB_PASSWORD | cut -d= -f2-)
    info "앱 Pod 내 DB_PASSWORD: $DB_PASS"
    info "샘플 앱이 SealedSecret 기반으로 전환 완료 ✓"
}

# ── 7. 암호화 방식 설명 & 보안 검증 ──────────────────────
security_demo() {
    step "Step 7: 보안 검증 — 왜 SealedSecret이 안전한가?"

    echo ""
    echo "  ┌─────────────────────────────────────────────────────┐"
    echo "  │         RSA-OAEP + AES-256-GCM 암호화 흐름          │"
    echo "  │                                                     │"
    echo "  │  1. kubeseal이 컨트롤러의 RSA 공개키를 가져옴       │"
    echo "  │  2. 랜덤 AES-256 세션키 생성                        │"
    echo "  │  3. 시크릿 데이터를 AES-256-GCM으로 암호화          │"
    echo "  │  4. AES 세션키를 RSA-OAEP(SHA-256)로 암호화         │"
    echo "  │  5. 암호화된 데이터 + 암호화된 키 = SealedSecret    │"
    echo "  │                                                     │"
    echo "  │  복호화는 클러스터 내 컨트롤러만 가능 (비밀키 보유) │"
    echo "  └─────────────────────────────────────────────────────┘"
    echo ""

    info "── 데모: SealedSecret YAML에서 비밀번호 추출 시도 ──"
    echo ""
    echo "  Git에 커밋된 SealedSecret의 DB_PASSWORD 필드:"
    ENCRYPTED=$(cat "$PROJECT_ROOT/manifests/sealed-secrets/dev-db-credentials.yaml" \
        | grep -A1 "DB_PASSWORD" | tail -1 | tr -d ' ')
    echo "  ${ENCRYPTED:0:80}..."
    echo ""
    echo "  → base64 디코딩해도 AES-256-GCM 암호문이므로 원본 복원 불가"
    echo "  → 클러스터의 비밀키 없이는 절대 복호화할 수 없음"
    echo ""

    info "── 비교: Phase 1의 평문 Secret ──"
    echo ""
    echo "  Phase 1에서는: echo 'c3VwZXItc2VjcmV0LXBhc3N3b3JkLTEyMw==' | base64 -d"
    echo "  결과: super-secret-password-123  ← 즉시 노출!"
    echo ""

    info "── Sealed Secrets 컨트롤러 키 정보 ──"
    echo ""
    kubectl get secrets -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key \
        -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp'
}

# ── 8. 최종 검증 ──────────────────────────────────────────
final_verification() {
    step "Phase 2 최종 검증"

    echo "═══════════════════════════════════════════════════"
    echo "  Phase 2 완료 요약"
    echo "═══════════════════════════════════════════════════"

    echo ""
    echo "📌 Sealed Secrets 컨트롤러:"
    kubectl get pods -n kube-system -l app.kubernetes.io/name=sealed-secrets

    echo ""
    echo "📌 SealedSecret 리소스 (Git에 안전하게 커밋 가능):"
    kubectl get sealedsecrets -A

    echo ""
    echo "📌 자동 생성된 Secret (클러스터 내에서만 복호화됨):"
    kubectl get secrets -A --field-selector type=Opaque \
        -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,CREATED:.metadata.creationTimestamp' \
        | grep -v "kube-system"

    echo ""
    echo "📌 Git에 커밋할 파일들:"
    ls -la "$PROJECT_ROOT/manifests/sealed-secrets/"

    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  다음 단계:"
    echo "    Phase 3 → External Secrets Operator + Vault"
    echo "    Phase 4 → Gatekeeper 정책 (평문 Secret 차단)"
    echo "═══════════════════════════════════════════════════"
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  Phase 2: Sealed Secrets - GitOps 안전 커밋      ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    install_kubeseal_cli
    install_sealed_secrets_controller
    create_sealed_secret_dev
    apply_and_verify
    create_multi_env_secrets
    switch_sample_app
    security_demo
    final_verification
}

main "$@"
