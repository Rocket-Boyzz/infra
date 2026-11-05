#!/usr/bin/env bash
# dev 서버(EC2)에서 SSM Run Command로 실행한다. backend 서버와 AI 서버가 같은 스크립트를 쓴다.
# deploy-dev 워크플로가 S3에 올린 compose.yaml과 .env를 받아 서비스를 다시 띄운다.
# 확인 주소를 주면, 띄운 컨테이너 안에서 그 주소로 요청이 가는지 확인한다(backend → AI 연결 확인).
# backend 서버는 배포 뒤에 서버의 8080이 원본 비밀 헤더 없이는 403을 주는지도 확인한다(공통 ADR-054).
#
# 사용: deploy.sh <S3 경로> <AWS 리전> <서비스> [확인 주소]
#   예: deploy.sh s3://naeil-dev-deploy-xxxx/dev/ai ap-northeast-2 ai
#       deploy.sh s3://naeil-dev-deploy-xxxx/dev/backend ap-northeast-2 backend http://ai.naeil-dev.internal:8000/health
set -euo pipefail

if [[ $# -lt 3 || $# -gt 4 ]]; then
  echo "사용: $0 <S3 경로> <AWS 리전> <서비스> [확인 주소]" >&2
  exit 2
fi

s3_prefix="$1"
region="$2"
service="$3"
check_url="${4:-}"
app_dir="/opt/naeil-dev/$service"
project="naeil-dev-$service"

mkdir -p "$app_dir"
cd "$app_dir"

aws s3 cp --region "$region" --quiet "$s3_prefix/compose.yaml" compose.yaml
# .env에는 비밀값이 있으므로 권한 600으로 받고, 받은 뒤 S3에서 지운다.
(umask 077 && aws s3 cp --region "$region" --quiet "$s3_prefix/.env" .env)
aws s3 rm --region "$region" --quiet "$s3_prefix/.env"

registry="$(grep -E '^[A-Z_]+_IMAGE=' .env | head -n 1 | cut -d= -f2 | cut -d/ -f1)"
aws ecr get-login-password --region "$region" \
  | docker login --username AWS --password-stdin "$registry" > /dev/null

echo "== $service 배포"
docker compose -p "$project" up -d --pull always --remove-orphans --wait --wait-timeout 300
docker compose -p "$project" ps

# backend 서버의 8080은 nginx(edge)가 받는다. 헤더 없는 요청이 403이 아니면 검사가 빠진 채 열린 것이므로 실패 처리한다.
if [[ "$service" == "backend" ]]; then
  echo "== $service 8080 원본 헤더 확인 (헤더 없는 요청은 403이어야 함)"
  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:8080/actuator/health || true)"
  if [[ "$status" != "403" ]]; then
    echo "오류: 헤더 없는 요청이 HTTP $status 입니다(403이어야 함). 8080이 원본 헤더를 확인하지 않습니다." >&2
    exit 1
  fi
  echo "403 확인"
fi

if [[ -n "$check_url" ]]; then
  echo "== $service → $check_url 연결 확인"
  container_id="$(docker compose -p "$project" ps -q "$service")"
  docker run --rm --network "container:$container_id" curlimages/curl:8.11.1 \
    -fsS --max-time 10 --retry 5 --retry-delay 3 --retry-all-errors "$check_url"
  echo
fi

docker image prune -f > /dev/null
echo "배포 완료"
