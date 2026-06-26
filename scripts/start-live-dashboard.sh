#!/usr/bin/env bash
# Live Dashboard 실행 헬퍼
# 사용법: ./scripts/start-live-dashboard.sh
set -euo pipefail

PROXY_PORT=8001
DASHBOARD_PATH="$(cd "$(dirname "$0")/.." && pwd)/live-dashboard.html"

# ── kubectl 체크 ──────────────────────────────────────────────────────────────
if ! command -v kubectl &>/dev/null; then
  echo "❌ kubectl이 설치되어 있지 않습니다."
  exit 1
fi

# ── 클러스터 연결 체크 ───────────────────────────────────────────────────────
echo "🔍 클러스터 연결 확인 중..."
if ! kubectl cluster-info &>/dev/null; then
  echo "❌ 클러스터에 연결되지 않았습니다. kubeconfig를 확인하세요."
  echo "   hint: kubectl config get-contexts"
  exit 1
fi
echo "✅ 클러스터 연결 OK: $(kubectl config current-context)"

# ── 기존 프록시 정리 ──────────────────────────────────────────────────────────
if lsof -ti:${PROXY_PORT} &>/dev/null; then
  echo "⚠️  포트 ${PROXY_PORT}이 이미 사용 중입니다. 기존 프로세스를 종료합니다..."
  kill "$(lsof -ti:${PROXY_PORT})" 2>/dev/null || true
  sleep 1
fi

# ── kubectl proxy 시작 ───────────────────────────────────────────────────────
echo "🚀 kubectl proxy 시작 (포트 ${PROXY_PORT})..."
kubectl proxy --port="${PROXY_PORT}" --accept-hosts='.*' &
PROXY_PID=$!
echo "   PID: ${PROXY_PID}"

# 프록시 준비 대기
sleep 1
if ! curl -sf "http://localhost:${PROXY_PORT}/version" &>/dev/null; then
  echo "❌ 프록시 시작 실패"
  kill "${PROXY_PID}" 2>/dev/null || true
  exit 1
fi
echo "✅ 프록시 준비 완료: http://localhost:${PROXY_PORT}"

# ── 브라우저 열기 ────────────────────────────────────────────────────────────
echo ""
echo "📊 라이브 대시보드: file://${DASHBOARD_PATH}"
echo ""

if command -v xdg-open &>/dev/null; then
  xdg-open "file://${DASHBOARD_PATH}" &>/dev/null &
elif command -v open &>/dev/null; then
  open "${DASHBOARD_PATH}" &>/dev/null &
elif command -v explorer.exe &>/dev/null; then
  # WSL2 환경
  WIN_PATH=$(wslpath -w "${DASHBOARD_PATH}")
  explorer.exe "${WIN_PATH}" &>/dev/null &
fi

echo "브라우저가 자동으로 열리지 않으면 위 파일을 직접 여세요."
echo "종료하려면 Ctrl+C를 누르세요."
echo ""

# 프록시를 포그라운드로 유지
wait "${PROXY_PID}"
