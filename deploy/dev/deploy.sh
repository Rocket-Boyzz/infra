#!/usr/bin/env bash
# dev 서버(EC2)에서 SSM Run Command로 실행한다. backend 서버와 AI 서버가 같은 스크립트를 쓴다.
# deploy-dev 워크플로가 S3에 올린 compose.yaml과 .env를 받아 서비스를 다시 띄운다.
# 확인 주소를 주면, 띄운 컨테이너 안에서 그 주소로 요청이 가는지 확인한다(backend → AI 연결 확인).
# backend 서버는 nginx(edge)를 항상 다시 만들고, 서버의 8080이 헤더 없이는 403, 서버 .env의 원본 비밀 값을 붙이면 200을 주는지도 확인한다(공통 ADR-054).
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

# backend 서버의 8080은 nginx(edge)가 받는다(공통 ADR-054).
if [[ "$service" == "backend" ]]; then
  # nginx 설정은 compose configs.content로 들어가므로, 값(ORIGIN_VERIFY_SECRET·_NEXT)만 바뀐 배포에서
  # compose가 edge를 다시 만드는지는 compose 버전에 따라 보장되지 않는다. 낡은 값이 남지 않도록 항상 다시 만든다.
  # backend도 새 이미지 태그로 매번 다시 만들어지므로 추가 중단은 짧다(edge 재시작 몇 초).
  docker compose -p "$project" up -d --wait --wait-timeout 120 --force-recreate --no-deps edge
  docker compose -p "$project" ps

  # 헤더 없는 요청이 403이 아니면 검사가 빠진 채 열린 것이므로 실패 처리한다.
  echo "== $service 8080 원본 헤더 확인 (헤더 없는 요청은 403, 서버 .env의 값을 붙이면 200이어야 함)"
  health_url="http://127.0.0.1:8080/actuator/health"
  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$health_url" || true)"
  if [[ "$status" != "403" ]]; then
    echo "오류: 헤더 없는 요청이 HTTP $status 입니다(403이어야 함). 8080이 원본 헤더를 확인하지 않습니다." >&2
    exit 1
  fi
  echo "헤더 없음 → 403 확인"

  # 값을 붙인 요청이 통과하는지 확인한다. nginx가 .env의 현재 값(교체 중에는 NEXT도)을 실제로 받고 있다는 증거다.
  # 값이 화면·로그·ps에 남지 않게 명령줄 인자로 넘기지 않고, 권한 600 임시 파일에 헤더 한 줄로 써서 curl -H @파일로 넘긴다.
  # (이 구간에서 set -x를 켜지 않는다.)
  header_file="$(umask 077 && mktemp)"
  trap 'rm -f "$header_file"' EXIT

  # .env에서 해당 키 한 줄의 값만 읽는다. 키 이름 뒤 '='까지 맞춰 ORIGIN_VERIFY_SECRET이 _NEXT 줄과 겹치지 않게 한다.
  env_value() {
    grep -m 1 "^$1=" .env | cut -d= -f2- || true
  }

  expect_origin_ok() {
    local key="$1" value status
    value="$(env_value "$key")"
    if [[ -z "$value" ]]; then
      echo "오류: .env에 $key 값이 없습니다." >&2
      exit 1
    fi
    printf 'X-Origin-Verify: %s\n' "$value" > "$header_file"
    status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "@$header_file" "$health_url" || true)"
    if [[ "$status" != "200" ]]; then
      echo "오류: $key 값을 붙인 요청이 HTTP $status 입니다(200이어야 함). nginx가 이 값을 받지 않습니다." >&2
      exit 1
    fi
    echo "$key → 200 확인"
  }

  expect_origin_ok ORIGIN_VERIFY_SECRET
  if [[ -n "$(env_value ORIGIN_VERIFY_SECRET_NEXT)" ]]; then
    expect_origin_ok ORIGIN_VERIFY_SECRET_NEXT
  fi
  rm -f "$header_file"
else
  docker compose -p "$project" ps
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
