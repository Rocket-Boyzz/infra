#!/usr/bin/env bash
# dev 서버(EC2)에서 SSM Run Command로 실행한다.
# deploy-dev 워크플로가 S3에 올린 compose.yaml과 .env를 받아 서비스를 다시 띄우고,
# backend 컨테이너에서 AI 서버까지 요청이 가는지 확인한다.
#
# 사용: deploy.sh <S3 경로> <AWS 리전>
#   예: deploy.sh s3://naeil-dev-deploy-xxxx/dev ap-northeast-2
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "사용: $0 <S3 경로> <AWS 리전>" >&2
  exit 2
fi

s3_prefix="$1"
region="$2"
app_dir=/opt/naeil-dev
project=naeil-dev

mkdir -p "$app_dir"
cd "$app_dir"

aws s3 cp --region "$region" --quiet "$s3_prefix/compose.yaml" compose.yaml
# .env에는 비밀값이 있으므로 권한 600으로 받고, 받은 뒤 S3에서 지운다.
(umask 077 && aws s3 cp --region "$region" --quiet "$s3_prefix/.env" .env)
aws s3 rm --region "$region" --quiet "$s3_prefix/.env"

registry="$(grep -E '^BACKEND_IMAGE=' .env | cut -d= -f2 | cut -d/ -f1)"
aws ecr get-login-password --region "$region" \
  | docker login --username AWS --password-stdin "$registry" > /dev/null

echo "== 서비스 배포"
docker compose -p "$project" up -d --pull always --remove-orphans --wait --wait-timeout 300
docker compose -p "$project" ps

echo "== backend → AI 연결 확인"
backend_id="$(docker compose -p "$project" ps -q backend)"
docker run --rm --network "container:$backend_id" curlimages/curl:8.11.1 \
  -fsS --max-time 10 http://ai:8000/health
echo

docker image prune -f > /dev/null
echo "배포 완료"
