#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 2 부록: Sealed Secrets 키 로테이션 시나리오
#
# 실행 시점: Phase 2 완료 후, 키 로테이션 데모가 필요할 때
# 주의: 새 키 생성 후 기존 SealedSecret은 재암호화 필요
# ============================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }

echo ""
echo "╔══════════════════════════════════════════════════╗"
echo "║  Sealed Secrets 키 로테이션 데모                  ║"
echo "╚══════════════════════════════════════════════════╝"
echo ""

# ── 1. 현재 키 확인 ──────────────────────────────────────
info "현재 Sealed Secrets 키 목록:"
kubectl get secrets -n kube-system \
    -l sealedsecrets.bitnami.com/sealed-secrets-key \
    -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp'

echo ""

# ── 2. 키 로테이션 트리거 ────────────────────────────────
info "컨트롤러를 재시작하여 새 키 생성 트리거..."
warn "기존 키는 삭제되지 않음 — 기존 SealedSecret 복호화에 계속 사용됨"
echo ""

# 컨트롤러의 key-renewal-period는 기본 30일
# 즉시 새 키를 원하면 컨트롤러에 --key-renew-period=0 을 설정하고 재시작
# 여기서는 라벨로 새 키를 수동 확인하는 방식으로 데모

kubectl rollout restart deployment/sealed-secrets-controller -n kube-system
kubectl rollout status deployment/sealed-secrets-controller -n kube-system --timeout=60s

sleep 5

info "로테이션 후 키 목록:"
kubectl get secrets -n kube-system \
    -l sealedsecrets.bitnami.com/sealed-secrets-key \
    -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp'

# ── 3. 새 공개키로 기존 SealedSecret 재암호화 ────────────
echo ""
info "새 공개 인증서 추출..."
kubeseal --fetch-cert \
    --controller-name=sealed-secrets-controller \
    --controller-namespace=kube-system \
    > "$PROJECT_ROOT/phase2/sealed-secrets-pub-cert.pem"

info "새 인증서로 dev SealedSecret 재암호화..."

# 기존 Secret에서 원본 값을 읽어서 새 SealedSecret 생성
DB_USER=$(kubectl get secret sample-db-credentials-sealed -n dev -o jsonpath='{.data.DB_USERNAME}' | base64 -d)
DB_PASS=$(kubectl get secret sample-db-credentials-sealed -n dev -o jsonpath='{.data.DB_PASSWORD}' | base64 -d)
DB_HOST=$(kubectl get secret sample-db-credentials-sealed -n dev -o jsonpath='{.data.DB_HOST}' | base64 -d)

kubectl create secret generic sample-db-credentials-sealed \
    --namespace=dev \
    --from-literal=DB_USERNAME="$DB_USER" \
    --from-literal=DB_PASSWORD="$DB_PASS" \
    --from-literal=DB_HOST="$DB_HOST" \
    --dry-run=client -o yaml \
| kubeseal \
    --controller-name=sealed-secrets-controller \
    --controller-namespace=kube-system \
    --format yaml \
    > "$PROJECT_ROOT/manifests/sealed-secrets/dev-db-credentials.yaml"

kubectl apply -f "$PROJECT_ROOT/manifests/sealed-secrets/dev-db-credentials.yaml"

info "재암호화 완료 — 새 SealedSecret이 최신 키로 암호화됨"

echo ""
echo "═══════════════════════════════════════════════════"
echo "  키 로테이션 핵심 포인트 (심사 질의 대비)"
echo ""
echo "  Q: 키가 유출되면?"
echo "  A: 새 키 생성 후 모든 SealedSecret 재암호화."
echo "     기존 키 삭제 전까지 이전 SealedSecret도 복호화 가능."
echo "     키 로테이션은 '교체'가 아닌 '추가'로 동작."
echo ""
echo "  Q: 키 로테이션 주기는?"
echo "  A: 기본 30일. --key-renew-period 플래그로 조정 가능."
echo ""
echo "  Q: 키 백업은?"
echo "  A: kubectl get secret -n kube-system \\             "
echo "       -l sealedsecrets.bitnami.com/sealed-secrets-key \\"
echo "       -o yaml > sealed-secrets-keys-backup.yaml"
echo "     이 백업 파일은 절대 Git에 커밋하면 안 됨!"
echo "═══════════════════════════════════════════════════"
