# 🔐 Kubernetes Native Secret Management Platform

CNCF 오픈소스 기반 **시크릿 관리 자동화 플랫폼**으로, Kubernetes Secret의 평문 노출 문제를 해결합니다.

Sealed Secrets, External Secrets Operator, OPA/Gatekeeper, Reloader를 통합하여 시크릿의 **암호화 저장 → 외부 저장소 연동 → 정책 기반 차단 → 자동 로테이션** 전체 라이프사이클을 자동화합니다.

---

## 해결하는 문제

Kubernetes Secret은 base64 인코딩일 뿐 **암호화가 아닙니다**.

```bash
# 이것만으로 비밀번호가 즉시 노출됩니다
kubectl get secret db-credentials -o jsonpath='{.data.DB_PASSWORD}' | base64 -d
# → super-secret-password-123
```

GitGuardian 2024 보고서 기준, 공개 레포에서 연간 **1,200만 건 이상** 시크릿 노출이 발생하고 있으며, Verizon DBIR에 따르면 시크릿 노출 사고 1건의 평균 대응 비용은 **$1.2M**입니다.

---

## 아키텍처

```
┌─────────────────────────────────────────────────────────────────┐
│            Kubernetes Native Secret Management Platform         │
│                                                                 │
│  ┌──────────────┐  ┌───────────────┐  ┌──────────────────────┐ │
│  │ Sealed       │  │ External      │  │ OPA/Gatekeeper       │ │
│  │ Secrets      │  │ Secrets Op.   │  │                      │ │
│  │              │  │               │  │ • 평문 Secret 차단   │ │
│  │ • Git 암호화 │  │ • Vault 동기화│  │ • 취약 비밀번호 경고 │ │
│  │ • RSA-OAEP   │  │ • 자동 갱신   │  │ • 감사(Audit)       │ │
│  │ • AES-256-GCM│  │ • refreshInt  │  │                      │ │
│  └──────┬───────┘  └───────┬───────┘  └──────────┬───────────┘ │
│         │                  │                      │             │
│         ▼                  ▼                      ▼             │
│  ┌─────────────────────────────────────────────────────────────┐│
│  │                  Kubernetes Secret                          ││
│  └─────────────────────────┬───────────────────────────────────┘│
│                            │                                    │
│                            ▼                                    │
│  ┌──────────────┐  ┌───────────────┐  ┌──────────────────────┐ │
│  │ Reloader     │  │ Prometheus    │  │ Grafana              │ │
│  │              │  │               │  │                      │ │
│  │ • Secret 변경│  │ • 메트릭 수집 │  │ • 대시보드           │ │
│  │ • Pod 재시작 │  │ • 알림 규칙   │  │ • 시각화             │ │
│  └──────────────┘  └───────────────┘  └──────────────────────┘ │
│                                                                 │
│  cert-manager: TLS 인증서 자동 관리                             │
└─────────────────────────────────────────────────────────────────┘
```

---

## 기술 스택

| 컴포넌트 | 역할 | CNCF 단계 |
|---------|------|----------|
| **Sealed Secrets** (Bitnami) | Git에 안전하게 시크릿 암호화 커밋 | — |
| **External Secrets Operator** | 외부 저장소(Vault)와 K8s Secret 자동 동기화 | Incubating |
| **HashiCorp Vault** | 시크릿 원본 저장소 (클러스터 외부 격리) | — |
| **OPA/Gatekeeper** | 평문 시크릿 생성 차단 정책 | Graduated |
| **Stakater Reloader** | 시크릿 변경 시 Deployment 자동 재시작 | — |
| **Prometheus + Grafana** | 메트릭 수집 및 대시보드 시각화 | Graduated |
| **cert-manager** | TLS 인증서 자동 관리 | Graduated |

---

## 프로젝트 구조

```
k8s-secret-platform/
├── phase1/
│   └── kind-config.yaml                    # kind 클러스터 설정
├── phase3/
│   ├── vault-values.yaml                   # Vault Helm values
│   └── eso-values.yaml                     # ESO Helm values
├── phase7/
│   └── prometheus-grafana-values.yaml      # Prometheus + Grafana values
├── manifests/
│   ├── namespaces/
│   │   └── namespaces.yaml                 # dev/staging/prod/secret-system/monitoring
│   ├── sample-app/
│   │   └── sample-app.yaml                 # DB 시크릿 참조 테스트 앱
│   ├── sealed-secrets/                     # SealedSecret YAML (실행 시 생성)
│   ├── external-secrets/
│   │   ├── cluster-secret-store.yaml       # ClusterSecretStore (Vault 연결)
│   │   └── external-secrets.yaml           # ExternalSecret (환경별 동기화)
│   ├── gatekeeper/
│   │   ├── gatekeeper-sync-config.yaml     # Namespace/Secret 캐시 설정
│   │   ├── templates/                      # ConstraintTemplate (3개)
│   │   └── constraints/                    # Constraint 인스턴스 (deny/warn)
│   └── monitoring/
│       └── grafana-dashboard-configmap.yaml
├── scripts/
│   ├── phase1-setup.sh                     # 기반 환경 구축
│   ├── phase2-setup.sh                     # Sealed Secrets 설치/검증
│   ├── phase2-key-rotation.sh              # 키 로테이션 데모
│   ├── phase3-setup.sh                     # ESO + Vault 설치/검증
│   ├── phase3-vault-bootstrap.sh           # Vault 초기화
│   ├── phase4-setup.sh                     # Gatekeeper 정책 배포/테스트
│   ├── phase5-setup.sh                     # Reloader 설치/자동 재시작 데모
│   ├── phase6-setup.sh                     # 통합 E2E 시나리오 테스트
│   ├── phase7-setup.sh                     # Prometheus + Grafana 설치
│   └── teardown.sh                         # 클러스터 삭제
└── README.md
```

---

## 사전 요구사항

- Docker Desktop (WSL2 권장)
- [kind](https://kind.sigs.k8s.io/) v0.20+
- [kubectl](https://kubernetes.io/docs/tasks/tools/) v1.28+
- [Helm](https://helm.sh/) v3.12+
- [kubeseal](https://github.com/bitnami-labs/sealed-secrets/releases) v0.27+
- [vault CLI](https://releases.hashicorp.com/vault/) v1.15+

---

## 빠른 시작

```bash
git clone https://github.com/leesean2/k8s-secret-platform.git
cd k8s-secret-platform
chmod +x scripts/*.sh

# Phase 1~7 순차 실행
./scripts/phase1-setup.sh    # 기반 환경 (kind + cert-manager + 샘플 앱)
./scripts/phase2-setup.sh    # Sealed Secrets (GitOps 암호화 커밋)
./scripts/phase3-setup.sh    # External Secrets Operator + Vault
./scripts/phase4-setup.sh    # OPA/Gatekeeper (평문 Secret 차단)
./scripts/phase5-setup.sh    # Reloader (시크릿 변경 시 자동 재시작)
./scripts/phase6-setup.sh    # 통합 E2E 시나리오 테스트
./scripts/phase7-setup.sh    # Prometheus + Grafana 대시보드
```

### 접속 정보

| 서비스 | URL | 인증 |
|--------|-----|------|
| Grafana | http://localhost:30300 | admin / secret-platform |
| Vault UI | http://localhost:30200 | Token: root |
| 샘플 앱 | http://localhost:30080 | — |

---

## 주요 기능 데모

### 1. 평문 Secret 차단 (Gatekeeper)

```bash
$ kubectl create secret generic test-plain --namespace=dev --from-literal=password='insecure'
Error: admission webhook "validation.gatekeeper.sh" denied the request:
  Secret 'dev/test-plain' 생성 거부: 관리 도구(Sealed Secrets 또는 External Secrets)를
  통해 생성해야 합니다. 평문 Secret 직접 생성은 허용되지 않습니다.
```

### 2. SealedSecret으로 안전한 Git 커밋

```bash
# Secret → SealedSecret 암호화 (RSA-OAEP + AES-256-GCM)
kubectl create secret generic db-creds --namespace=dev \
  --from-literal=password='my-secret' --dry-run=client -o yaml \
| kubeseal --controller-name=sealed-secrets-controller \
  --controller-namespace=kube-system --format yaml > sealed-db-creds.yaml

# 암호화된 파일은 Git에 안전하게 커밋 가능
git add sealed-db-creds.yaml && git commit -m "Add encrypted DB credentials"
```

### 3. 시크릿 자동 로테이션 E2E

```bash
# Vault에서 비밀번호 변경
vault kv put secret/dev/db-credentials DB_PASSWORD="new-password-123"

# 자동 파이프라인 동작:
# Vault 변경 → ESO 동기화 (1분) → K8s Secret 갱신 → Reloader Pod 재시작
# 수동 작업 필요 없음
```

---

## 유사 서비스 비교

| | HashiCorp Vault Enterprise | AWS Secrets Manager | 본 프로젝트 |
|---|---|---|---|
| **라이선스 비용** | 연 $50K+ | 시크릿당 $0.40/월 | 무료 (오픈소스) |
| **운영 복잡도** | Vault 클러스터 별도 운영 | AWS 종속 | K8s 안에서 동작 |
| **GitOps 통합** | 별도 구성 필요 | 불가 | Sealed Secrets 네이티브 |
| **멀티클라우드** | 가능하나 비용 증가 | 불가 | 완전 이식 가능 |
| **정책 기반 차단** | Sentinel (유료) | 없음 | OPA/Gatekeeper (무료) |

---

## Grafana 대시보드

| 패널 | 설명 |
|------|------|
| Gatekeeper 정책 위반 | 평문 Secret 생성 시도 모니터링 |
| Opaque Secret 총 개수 | 클러스터 내 전체 시크릿 수 |
| 네임스페이스별 Secret 현황 | dev/staging/prod 환경별 분포 |
| Secret 수 변화 추이 | 시간별 시크릿 생성/삭제 추적 |
| 컴포넌트 Pod Ready 상태 | 전체 플랫폼 헬스 체크 |

---

## 클러스터 삭제

```bash
./scripts/teardown.sh
```

---

## SecretOps Console (웹 대시보드)

두 가지 대시보드가 포함되어 있습니다.

| 파일 | 설명 |
|---|---|
| `index.html` | 목 데이터 기반 UI 미리보기 (클러스터 불필요) |
| **`live-dashboard.html`** | **실제 클러스터 데이터 실시간 연동** (kubectl proxy 필요) |

### 라이브 대시보드 실행 (실제 수치)

```bash
# 방법 1: 자동 스크립트 (WSL2/Linux/macOS)
./scripts/start-live-dashboard.sh

# 방법 2: 수동 실행
kubectl proxy --port=8001   # 터미널에서 실행 후 유지
# 브라우저에서 live-dashboard.html 열기
```

라이브 대시보드는 `kubectl proxy`를 통해 K8s API에서 직접 데이터를 가져옵니다.  
30초마다 자동 갱신되며, 연결 실패 시 화면에 가이드가 표시됩니다.

| 탭 | 실제 데이터 출처 |
|---|---|
| **Dashboard** | `/api/v1/secrets`, `/api/v1/pods` — 네임스페이스별 시크릿 수 · 컴포넌트 Pod Ready 상태 |
| **Secrets** | `/api/v1/secrets` — 전체 시크릿 목록 (키 이름만 표시, 값 미노출) |
| **Sync** | `/apis/external-secrets.io/v1beta1/externalsecrets` — ESO 동기화 상태 · Vault Pod 상태 |
| **Policy** | `/apis/templates.gatekeeper.sh/v1/constrainttemplates` — Gatekeeper 정책 템플릿 |

---

## 라이선스

MIT License
