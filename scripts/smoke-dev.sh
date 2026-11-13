#!/usr/bin/env bash
# 배포한 dev 환경을 브라우저와 같은 경로(CloudFront)로 확인한다.
#   1. 프론트 정적 파일: GET /           → 200, HTML
#   2. 프론트 라우트:   GET /없는/경로   → 200, index.html (SPA 경로 처리)
#   3. backend:         GET /actuator/health → 200, "UP"
# backend → AI 연결은 서버 안에서 deploy/dev/deploy.sh가 확인한다.
#
# 사용: scripts/smoke-dev.sh <기본 주소>
#   예: scripts/smoke-dev.sh https://d1234abcd.cloudfront.net
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "사용: $0 <기본 주소>" >&2
  exit 2
fi

base_url="${1%/}"
attempts=10
failed=0

# 배포 직후 CloudFront 반영이 늦을 수 있어 몇 번 다시 시도한다.
check() {
  local name="$1" path="$2" expect="$3" body i
  for ((i = 1; i <= attempts; i++)); do
    if body="$(curl -fsS --max-time 10 "$base_url$path")" && grep -q -- "$expect" <<< "$body"; then
      echo "통과: $name ($path)"
      return 0
    fi
    sleep 6
  done
  echo "실패: $name ($path) 응답에 '$expect'가 없습니다." >&2
  failed=1
}

check "프론트 정적 파일" "/" '<div id="root"'
check "프론트 라우트" "/smoke/route-check" '<div id="root"'
check "backend 헬스체크" "/actuator/health" '"UP"'

exit "$failed"
