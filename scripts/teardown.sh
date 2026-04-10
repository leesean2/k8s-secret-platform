#!/bin/bash
set -euo pipefail

CLUSTER_NAME="secret-platform"

echo "⚠️  클러스터 '$CLUSTER_NAME' 을 삭제합니다."
read -p "계속하시겠습니까? (y/N): " confirm

if [[ "$confirm" =~ ^[Yy]$ ]]; then
    kind delete cluster --name "$CLUSTER_NAME"
    echo "✅ 클러스터 삭제 완료"
else
    echo "취소됨"
fi
