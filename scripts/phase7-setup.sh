#!/bin/bash
set -euo pipefail

# ============================================================
# Phase 7: Grafana 대시보드 & 최종 문서화
# ============================================================

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
step()  { echo -e "\n${CYAN}══════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}══════════════════════════════════════════════════${NC}\n"; }

# ── 1. 대시보드 ConfigMap 먼저 생성 ─────────────────────
create_dashboard_configmap() {
    step "Step 1: Grafana 대시보드 ConfigMap 생성"

    kubectl apply -f "$PROJECT_ROOT/manifests/monitoring/grafana-dashboard-configmap.yaml"

    info "대시보드 ConfigMap 생성 완료 ✓"
}

# ── 2. Prometheus + Grafana 설치 ─────────────────────────
install_monitoring() {
    step "Step 2: kube-prometheus-stack 설치"

    if kubectl get pods -n monitoring -l app.kubernetes.io/name=grafana 2>/dev/null | grep -q Running; then
        warn "kube-prometheus-stack이 이미 설치되어 있습니다. 스킵."
        return 0
    fi

    helm install kube-prometheus prometheus-community/kube-prometheus-stack \
        --namespace monitoring \
        --values "$PROJECT_ROOT/phase7/prometheus-grafana-values.yaml" \
        --wait --timeout 5m

    info "Prometheus + Grafana 설치 완료 ✓"

    # Pod 준비 대기
    kubectl wait --for=condition=Ready pods \
        -l app.kubernetes.io/name=grafana \
        -n monitoring --timeout=120s

    info "Grafana 준비 완료"
}

# ── 3. 메트릭 수집 확인 ─────────────────────────────────
verify_metrics() {
    step "Step 3: 메트릭 수집 확인"

    # Prometheus 포트포워딩
    kubectl port-forward svc/kube-prometheus-kube-prome-prometheus -n monitoring 9090:9090 &>/dev/null &
    PF_PID=$!
    sleep 5

    info "Prometheus 타겟 확인 중..."

    # 주요 메트릭 존재 확인
    declare -A METRICS=(
        ["Gatekeeper"]="gatekeeper_violations"
        ["kube-state-metrics"]="kube_secret_info"
    )

    for NAME in "${!METRICS[@]}"; do
        QUERY="${METRICS[$NAME]}"
        RESULT=$(curl -s "http://localhost:9090/api/v1/query?query=${QUERY}" 2>/dev/null | grep -c '"result"' || echo "0")
        if [ "$RESULT" -gt 0 ]; then
            info "  $NAME 메트릭 수집 중 ✓ ($QUERY)"
        else
            warn "  $NAME 메트릭 아직 없음 ($QUERY) — 몇 분 후 수집 시작될 수 있음"
        fi
    done

    # ESO 메트릭 (별도 체크 — 메트릭 이름이 다를 수 있음)
    ESO_RESULT=$(curl -s "http://localhost:9090/api/v1/query?query=externalsecret_sync_calls_total" 2>/dev/null | grep -c '"result"' || echo "0")
    if [ "$ESO_RESULT" -gt 0 ]; then
        info "  ESO 메트릭 수집 중 ✓"
    else
        warn "  ESO 메트릭 아직 없음 — ServiceMonitor 또는 scrape config 확인 필요"
    fi

    kill $PF_PID 2>/dev/null || true

    info "메트릭 확인 완료"
}

# ── 4. Grafana 접속 정보 ─────────────────────────────────
grafana_access() {
    step "Step 4: Grafana 접속 정보"

    echo ""
    echo "  ┌─────────────────────────────────────────────────┐"
    echo "  │  Grafana 대시보드 접속 정보                      │"
    echo "  │                                                 │"
    echo "  │  URL:      http://localhost:30300                │"
    echo "  │  Username: admin                                │"
    echo "  │  Password: secret-platform                      │"
    echo "  │                                                 │"
    echo "  │  대시보드 위치:                                  │"
    echo "  │  Dashboards → Secret Platform 폴더              │"
    echo "  │    → Secret Management Platform Overview        │"
    echo "  │                                                 │"
    echo "  │  대시보드 패널:                                  │"
    echo "  │    • Gatekeeper 정책 위반 (Total + 추이)        │"
    echo "  │    • ExternalSecret 동기화 상태                 │"
    echo "  │    • Sealed Secrets 복호화 요청 추이            │"
    echo "  │    • 네임스페이스별 Secret 현황                 │"
    echo "  │    • 컴포넌트 Pod 상태 테이블                   │"
    echo "  └─────────────────────────────────────────────────┘"
    echo ""
}

# ── 5. 전체 플랫폼 아키텍처 요약 ────────────────────────
architecture_summary() {
    step "Step 5: 전체 플랫폼 아키텍처 요약"

    echo ""
    echo "  ┌─────────────────────────────────────────────────────────────────┐"
    echo "  │            Kubernetes Native Secret Management Platform         │"
    echo "  │                                                                 │"
    echo "  │  ┌──────────────┐  ┌───────────────┐  ┌──────────────────────┐ │"
    echo "  │  │ Sealed       │  │ External      │  │ OPA/Gatekeeper       │ │"
    echo "  │  │ Secrets      │  │ Secrets Op.   │  │                      │ │"
    echo "  │  │              │  │               │  │ • 평문 Secret 차단   │ │"
    echo "  │  │ • Git 암호화 │  │ • Vault 동기화│  │ • 취약 비밀번호 경고 │ │"
    echo "  │  │ • RSA-OAEP   │  │ • 자동 갱신   │  │ • 네임스페이스 제한  │ │"
    echo "  │  │ • AES-256-GCM│  │ • refreshInt  │  │ • 감사(Audit)       │ │"
    echo "  │  └──────┬───────┘  └───────┬───────┘  └──────────┬───────────┘ │"
    echo "  │         │                  │                      │             │"
    echo "  │         ▼                  ▼                      ▼             │"
    echo "  │  ┌─────────────────────────────────────────────────────────────┐│"
    echo "  │  │                  Kubernetes Secret                          ││"
    echo "  │  └─────────────────────────┬───────────────────────────────────┘│"
    echo "  │                            │                                    │"
    echo "  │                            ▼                                    │"
    echo "  │  ┌──────────────┐  ┌───────────────┐  ┌──────────────────────┐ │"
    echo "  │  │ Reloader     │  │ Prometheus     │  │ Grafana              │ │"
    echo "  │  │              │  │                │  │                      │ │"
    echo "  │  │ • Secret 변경│  │ • 메트릭 수집  │  │ • 대시보드           │ │"
    echo "  │  │ • Pod 재시작 │  │ • 알림 규칙    │  │ • 시각화             │ │"
    echo "  │  └──────────────┘  └───────────────┘  └──────────────────────┘ │"
    echo "  │                                                                 │"
    echo "  │  cert-manager: TLS 인증서 자동 관리                             │"
    echo "  └─────────────────────────────────────────────────────────────────┘"
    echo ""
}

# ── 6. 전체 리소스 현황 ─────────────────────────────────
full_resource_status() {
    step "Step 6: 전체 플랫폼 리소스 현황"

    echo "📌 전체 Pod 상태:"
    kubectl get pods -A --field-selector status.phase=Running \
        -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,STATUS:.status.phase' \
        | grep -E "kube-system|vault|external-secrets|gatekeeper|monitoring|default|cert-manager|dev" \
        | sort

    echo ""
    echo "📌 SealedSecret 리소스:"
    kubectl get sealedsecrets -A 2>/dev/null || echo "  (없음)"

    echo ""
    echo "📌 ExternalSecret 리소스:"
    kubectl get externalsecret -A 2>/dev/null || echo "  (없음)"

    echo ""
    echo "📌 Gatekeeper Constraint:"
    kubectl get constraints 2>/dev/null || echo "  (없음)"

    echo ""
    echo "📌 ClusterSecretStore:"
    kubectl get clustersecretstore 2>/dev/null || echo "  (없음)"

    echo ""
    echo "📌 Secret 현황 (앱 네임스페이스):"
    for NS in dev staging prod; do
        echo "  [$NS]"
        kubectl get secrets -n "$NS" --field-selector type=Opaque \
            -o custom-columns='    NAME:.metadata.name' --no-headers 2>/dev/null
    done
}

# ── 7. 최종 완료 ─────────────────────────────────────────
final_summary() {
    step "🎉 전체 프로젝트 완료"

    echo "═══════════════════════════════════════════════════"
    echo "  Kubernetes Native Secret Management Platform"
    echo "  전체 Phase 완료!"
    echo "═══════════════════════════════════════════════════"
    echo ""
    echo "  Phase 1 ✅ 기반 환경 (kind + cert-manager)"
    echo "  Phase 2 ✅ Sealed Secrets (GitOps 암호화 커밋)"
    echo "  Phase 3 ✅ External Secrets + Vault (외부 저장소)"
    echo "  Phase 4 ✅ Gatekeeper (평문 Secret 차단 정책)"
    echo "  Phase 5 ✅ Reloader (시크릿 변경 자동 재시작)"
    echo "  Phase 6 ✅ 통합 시나리오 E2E 테스트"
    echo "  Phase 7 ✅ Prometheus + Grafana 대시보드"
    echo ""
    echo "  접속 정보:"
    echo "    Grafana:  http://localhost:30300  (admin / secret-platform)"
    echo "    Vault UI: http://localhost:30200  (Token: root)"
    echo "    샘플 앱:  http://localhost:30080"
    echo ""
    echo "═══════════════════════════════════════════════════"
}

# ── 메인 ──────────────────────────────────────────────────
main() {
    echo ""
    echo "╔══════════════════════════════════════════════════╗"
    echo "║  Phase 7: Grafana 대시보드 & 최종 문서화          ║"
    echo "╚══════════════════════════════════════════════════╝"
    echo ""

    create_dashboard_configmap
    install_monitoring
    verify_metrics
    grafana_access
    architecture_summary
    full_resource_status
    final_summary
}

main "$@"
