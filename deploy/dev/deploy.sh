#!/usr/bin/env bash
# dev 서버(EC2)에서 SSM Run Command로 실행한다. backend 서버와 AI 서버가 같은 스크립트를 쓴다.
# deploy-dev 워크플로가 S3에 올린 compose.yaml과 .env를 받아 서비스를 다시 띄운다.
# 확인 주소를 주면, 띄운 컨테이너 안에서 그 주소로 요청이 가는지 확인한다(backend → AI 연결 확인).
# backend 서버는 nginx(edge)를 항상 다시 만들고, 서버의 8080이 헤더 없이는 403, 서버 .env의 원본 비밀 값을 붙이면 200을 주는지도 확인한다(공통 ADR-054).
# backend 서버는 추가 설정 파일 묶음(files.tgz, scripts/pack-service-files.sh가 만듦)도 받아 config/ 아래에 푼다.
# 모니터링(ROC-142, 공통 ADR-046)은 backend·edge 배포와 위 확인이 끝난 맨 마지막에 띄운다.
#   backend 서버: node-exporter(/metrics 200) → Prometheus(/-/ready 200, 설정이 바뀌었을 때만 다시 만듦) → Grafana(/api/health 200, 매번 다시 만듦) 순서다.
#   AI 서버: ai 배포와 헬스체크가 끝난 뒤 node-exporter(/metrics 200)를 띄운다.
# 그래서 모니터링 문제가 서비스 배포와 원본 헤더 확인을 막지 않는다. 한 단계가 실패해도 나머지 단계는 계속하고,
# 모두 끝난 뒤 실패한 단계를 알리며 배포를 실패로 끝낸다.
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

# 서비스별 추가 설정 파일. 묶음을 올리는 서비스(지금은 backend)만 받는다.
# 서버 역할은 버킷 목록을 볼 수 없어 파일 이름을 모르므로, 하나로 묶인 파일을 받아 config/에 푼다.
# 이전 묶음에만 있던 파일이 남지 않도록 새 폴더에 푼 뒤 통째로 바꾼다. 데이터 볼륨은 건드리지 않는다.
# .env(비밀값)를 받아 S3에서 지우기 전에 한다. 묶음을 못 받으면 여기서 멈추고 .env는 S3에 그대로 남아 다시 배포할 수 있다.
fetch_service_files() {
  aws s3 cp --region "$region" --quiet "$s3_prefix/files.tgz" files.tgz
  rm -rf config.new config.old
  mkdir config.new
  tar -xzf files.tgz -C config.new --no-same-owner
  # Prometheus(nobody)·Grafana(472) 컨테이너는 root가 아닌 사용자로 실행되므로 누구나 읽을 수 있어야 한다.
  chmod -R a+rX config.new
  # 교체 도중에 멈춰도 config가 반쯤 지워진 채로 남지 않게 옛 폴더를 옆으로 치운 뒤 새 폴더를 놓는다.
  if [[ -d config ]]; then
    mv config config.old
  fi
  mv config.new config
  rm -rf config.old
  rm -f files.tgz
  echo "설정 파일: $(cd config && find . -type f | sort | paste -sd ' ' -)"
}

if [[ "$service" == "backend" ]]; then
  fetch_service_files
fi

# .env에는 비밀값이 있으므로 권한 600으로 받고, 받은 뒤 S3에서 지운다.
(umask 077 && aws s3 cp --region "$region" --quiet "$s3_prefix/.env" .env)
aws s3 rm --region "$region" --quiet "$s3_prefix/.env"

registry="$(grep -E '^[A-Z_]+_IMAGE=' .env | head -n 1 | cut -d= -f2 | cut -d/ -f1)"
aws ecr get-login-password --region "$region" \
  | docker login --username AWS --password-stdin "$registry" > /dev/null

echo "== $service 배포"
if [[ "$service" == "backend" ]]; then
  # node-exporter·prometheus·grafana는 여기서 빼고 맨 마지막에 띄운다(위 설명). compose에 정의된 서비스라 --remove-orphans가 지우지 않는다.
  docker compose -p "$project" up -d --pull always --remove-orphans --wait --wait-timeout 300 backend edge
else
  # node-exporter는 ai 헬스체크까지 마친 뒤 맨 마지막에 띄운다(위 설명).
  docker compose -p "$project" up -d --pull always --remove-orphans --wait --wait-timeout 300 ai
fi

# 모니터링 단계 실패 목록. 단계 함수는 실패하면 return 1로 끝나야 한다(run_step 안에서는 set -e가 꺼져 있어 명령마다 || return 1을 붙인다).
monitoring_failures=()
run_step() {
  local name="$1"
  shift
  if ! "$@"; then
    monitoring_failures+=("$name")
  fi
}

# 서버 안(127.0.0.1)에서 주소가 200을 주는지 확인한다. 아니면 이유를 알리고 1을 돌려준다.
expect_http_200() {
  local label="$1" url="$2" status
  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" || true)"
  if [[ "$status" != "200" ]]; then
    echo "오류: $label 가 HTTP $status 입니다(200이어야 함)." >&2
    return 1
  fi
  echo "$label → 200 확인"
}

# 설정 파일 하나를 bind mount하는 서비스(Prometheus)를 띄운다. 마지막으로 성공 적용한 설정의 sha256(마커 파일)과 새 설정을 비교해
# 다르면 다시 만들고, 같더라도 컨테이너가 없거나 running·healthy가 아니면(설정 오류로 죽어 있던 경우) 다시 만든다. 그래야 고친 설정을 다시 배포할 때 복구된다.
# 마운트한 파일의 내용만 바뀐 배포에서는 compose가 컨테이너를 다시 만드는지 보장되지 않아 이 비교가 필요하다.
# 파일 bind mount는 만들 때의 inode를 붙들고 있어, 배포가 config/를 새 폴더로 바꿔도 실행 중인 컨테이너는 옛 파일(지워졌지만 열려 있음)을 본다.
# 해시가 같으면 내용이 같아서 문제가 없고, 컨테이너가 다시 시작될 때(OOM·서버 재부팅)는 경로를 다시 풀어 새 파일을 붙이므로 이 방식을 유지한다.
# 디렉터리를 마운트하는 Grafana는 이 방식이 맞지 않아(위 설명) 배포마다 다시 만든다(start_grafana).
# 마커 기록은 호출한 쪽이 준비 상태까지 확인한 뒤에 한다. 중간에 실패한 배포의 설정이 "적용됨"으로 남지 않게 하기 위해서다.
# 사용: up_with_config <서비스> <새 설정 해시> <마커 파일> <다시 만들 때 기다릴 초>
up_with_config() {
  local name="$1" new_hash="$2" marker="$3" wait_timeout="$4"
  local applied_hash container_id state reason=""

  applied_hash="$(cat "$marker" 2> /dev/null || true)"
  container_id="$(docker compose -p "$project" ps -a -q "$name")" || return 1

  if [[ "$new_hash" != "$applied_hash" ]]; then
    reason="설정이 바뀜"
  elif [[ -z "$container_id" ]]; then
    reason="컨테이너가 없음"
  else
    state="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container_id" || true)"
    if [[ "$state" != "running healthy" ]]; then
      reason="컨테이너 상태: $state"
    fi
  fi

  echo "== $service $name"
  if [[ -n "$reason" ]]; then
    echo "새 설정으로 다시 만든다 ($reason)"
    docker compose -p "$project" up -d --no-deps --wait --wait-timeout "$wait_timeout" --force-recreate "$name" || return 1
  else
    echo "설정 그대로라 다시 만들지 않는다"
    docker compose -p "$project" up -d --no-deps --wait --wait-timeout "$wait_timeout" "$name" || return 1
  fi
}

# node-exporter를 띄우고 /metrics를 확인한다. 설정 파일이 없어(수집기 목록은 compose 안에 있다) 해시 비교는 하지 않고,
# compose가 서비스 정의가 바뀌었을 때만 다시 만든다. 두 서버 모두 호스트 네트워크라 127.0.0.1:9100이 곧 서버의 9100이다.
start_node_exporter() {
  echo "== $service node-exporter"
  docker compose -p "$project" up -d --no-deps --wait --wait-timeout 120 node-exporter || return 1
  expect_http_200 "node-exporter /metrics" http://127.0.0.1:9100/metrics || return 1
}

# Prometheus를 띄우고 준비 상태를 확인한다. 설정(config/prometheus.yml) 처리는 up_with_config 설명과 같다.
# 수집 데이터는 이름 있는 볼륨에 있어 다시 만들어도 남는다.
start_prometheus() {
  local config_file="config/prometheus.yml" marker="prometheus.applied.sha256" new_hash

  if [[ ! -f "$config_file" ]]; then
    echo "오류: $config_file 이 없습니다. files.tgz에 prometheus.yml이 들어 있는지 확인하세요." >&2
    return 1
  fi
  new_hash="$(sha256sum "$config_file" | cut -d' ' -f1)" || return 1

  up_with_config prometheus "$new_hash" "$marker" 120 || return 1

  # 서버 안(127.0.0.1)에서 준비 상태를 확인한다. 이것만 Prometheus의 배포 성공 조건이다.
  expect_http_200 "Prometheus /-/ready" http://127.0.0.1:9090/-/ready || return 1
  printf '%s\n' "$new_hash" > "$marker" || return 1

  # 수집 대상 상태는 로그로만 남긴다. backend 이미지가 아직 /actuator/prometheus를 내지 않거나 AI 서버가 꺼져 있으면 DOWN일 수 있고, 배포 실패가 아니다.
  # 첫 수집이 끝날 때까지 최대 약 30초 기다린다. jq가 없을 수 있어 JSON에서 필요한 필드만 grep으로 뽑는다.
  local targets_json="" targets_url="http://127.0.0.1:9090/api/v1/targets?state=active"
  for _ in $(seq 1 10); do
    targets_json="$(curl -s --max-time 5 "$targets_url" || true)"
    if [[ -n "$targets_json" && "$targets_json" != *'"health":"unknown"'* ]]; then
      break
    fi
    sleep 3
  done
  echo "== Prometheus 수집 대상 (DOWN이어도 배포는 실패하지 않음)"
  # 대상 하나당 scrapePool, lastError, health 순서로 나온다. node job은 서버 둘(instance backend·ai)이라 두 줄이 나온다.
  # lastError에는 \"가 들어갈 수 있어 이스케이프된 따옴표까지 값으로 읽고, 줄마다 "키=값"으로 바꿔 처리한다.
  printf '%s' "$targets_json" | grep -oE '"(scrapePool|lastError|health)":"([^"\\]|\\.)*"' |
    sed -E 's/^"([A-Za-z]+)":"(.*)"$/\1=\2/; s/\\"/"/g' |
    awk '{ k = substr($0, 1, index($0, "=") - 1); v = substr($0, index($0, "=") + 1) }
         k == "scrapePool" { job = v }
         k == "lastError" { err = v }
         k == "health" { print "  " job ": " v ((v == "up" || err == "") ? "" : " (" err ")") }' || true
}

# Grafana를 띄우고 /api/health를 확인한다. 설정은 config/grafana/ 아래 폴더(데이터소스·대시보드 목록·대시보드 JSON)이고
# 읽기 전용 디렉터리로 마운트한다. fetch_service_files가 배포마다 config/를 새 폴더로 바꾸고 옛 폴더를 지우므로,
# 컨테이너를 다시 만들지 않으면 실행 중인 Grafana는 지워진 옛 폴더를 계속 보게 된다(대시보드 다시 읽기가 빈 폴더를 읽는다).
# 그래서 설정이 같아도 backend 배포마다 항상 다시 만든다. 사용자·설정은 이름 있는 볼륨(grafana_data)에 있어 남고,
# 몇 초 화면이 끊기는 것이 비용이다. 해시 비교가 필요 없어 마커 파일도 쓰지 않는다.
# 비밀번호(GRAFANA_ADMIN_PASSWORD)는 .env에서 compose가 넘긴다.
start_grafana() {
  local config_dir="config/grafana"

  if [[ ! -d "$config_dir" ]]; then
    echo "오류: $config_dir 이 없습니다. files.tgz에 grafana 파일이 들어 있는지 확인하세요." >&2
    return 1
  fi

  echo "== $service grafana"
  echo "설정 폴더가 새로 바뀌었으므로 항상 다시 만든다"
  docker compose -p "$project" up -d --no-deps --wait --wait-timeout 180 --force-recreate grafana || return 1

  # 서버 안(127.0.0.1)에서 확인한다. 이것만 Grafana의 배포 성공 조건이다(로그인·대시보드 내용은 확인하지 않는다).
  expect_http_200 "Grafana /api/health" http://127.0.0.1:3000/api/health || return 1

  # 데이터소스·대시보드 프로비저닝에 실패해도 Grafana는 건강하게 뜬다. 오류 줄이 있으면 알린다(배포 실패는 아니다).
  # 우리가 쓰지 않는 plugins 프로비저닝 폴더가 없다는 오류는 매번 나는 소음이라 뺀다.
  # 알림 파일(provisioning/alerting, ROC-143)이 틀리면 Grafana가 기동하지 못해 위 컨테이너 건강 확인에서 먼저 실패한다.
  local provisioning_errors
  provisioning_errors="$(docker compose -p "$project" logs --no-log-prefix --since 5m grafana 2>&1 | grep -E 'level=(error|eror)' | grep -iE 'provision|dashboard|datasource' | grep -v 'no such file or directory' | head -n 5 || true)"
  if [[ -n "$provisioning_errors" ]]; then
    echo "경고: Grafana 프로비저닝 오류 로그가 있습니다(배포는 계속). 대시보드·데이터소스를 확인하세요:"
    printf '%s\n' "$provisioning_errors"
  fi
}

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

# 모니터링은 서비스 배포와 확인이 모두 끝난 뒤에 띄운다(위 설명).
run_step node-exporter start_node_exporter
if [[ "$service" == "backend" ]]; then
  run_step prometheus start_prometheus
  run_step grafana start_grafana
fi
docker compose -p "$project" ps

docker image prune -f > /dev/null

if [[ ${#monitoring_failures[@]} -gt 0 ]]; then
  echo "오류: 모니터링 단계가 실패했습니다: ${monitoring_failures[*]} (서비스는 이미 새 상태입니다. 위 로그를 확인하세요.)" >&2
  exit 1
fi
echo "배포 완료"
