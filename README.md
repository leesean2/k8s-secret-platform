# Kubernetes Native Secret Management Platform

CNCF 오픈소스 기반 시크릿 관리 자동화 플랫폼

## 프로젝트 구조

```
k8s-secret-platform/
├── phase1/
│   └── kind-config.yaml          # kind 클러스터 설정
├── manifests/
│   ├── namespaces/
│   │   └── namespaces.yaml       # dev/staging/prod/system/monitoring
│   └── sample-app/
│       └── sample-app.yaml       # DB 시크릿 참조하는 테스트 앱
├── scripts/
│   ├── phase1-setup.sh           # Phase 1 전체 자동 실행
│   └── teardown.sh               # 클러스터 삭제
└── README.md
```

## Phase 1 실행

```bash
# 실행 권한 부여
chmod +x scripts/*.sh

# Phase 1 실행 (클러스터 생성 → cert-manager → 네임스페이스 → 샘플 앱)
./scripts/phase1-setup.sh

# 샘플 앱 확인
curl http://localhost:30080

# 문제 시연: 시크릿이 base64 디코딩만으로 노출됨
kubectl get secret sample-db-credentials -n dev -o jsonpath='{.data.DB_PASSWORD}' | base64 -d
```

## 아키텍처 개요

| Phase | 컴포넌트 | 역할 |
|-------|---------|------|
| 1 | kind + cert-manager | 기반 환경 |
| 2 | Sealed Secrets | Git에 암호화된 시크릿 커밋 |
| 3 | External Secrets Operator + Vault | 외부 저장소 동기화 |
| 4 | OPA/Gatekeeper | 평문 시크릿 생성 차단 정책 |
| 5 | Reloader | 시크릿 변경 시 자동 재시작 |
| 6 | 통합 시나리오 | E2E 데모 |
| 7 | Grafana 대시보드 | 시크릿 상태 모니터링 |

## 사전 요구사항

- Docker Desktop (WSL2)
- kind
- kubectl
- Helm 3
