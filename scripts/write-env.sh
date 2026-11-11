#!/usr/bin/env bash
# 환경변수 목록(.env.example)에 적힌 키를 현재 셸 환경에서 읽어 .env 파일을 만든다.
# GitHub Actions에서는 Environment Secrets를 env로 넘긴 뒤 실행한다.
#
# 사용: scripts/write-env.sh <목록 파일> <출력 파일>
#   예: scripts/write-env.sh env/dev.backend.env.example .env
#
# - 값은 화면·로그에 출력하지 않는다. 키 이름만 출력한다.
# - REQUIRED_KEYS에 있는 키가 비어 있으면 파일을 만들지 않고 실패한다.
# - 나머지 키는 비어 있으면 경고만 하고 .env에 넣지 않는다(선택 키, 아직 미정인 키).
# - REQUIRED_KEYS는 목록 파일에 있는 키만 검사한다. 예: AI 서버 목록에는 DB 키가 없어 DB 키를 검사하지 않는다.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "사용: $0 <목록 파일> <출력 파일>" >&2
  exit 2
fi

example_file="$1"
output_file="$2"

# 없으면 서버가 기동하지 않는 키
#   backend: DB 접속, JWT 서명 키(기본값 없음), S3 이미지 저장소(STORAGE_TYPE=s3이면 나머지 셋이 필요),
#            CloudFront 원본 확인 값(ORIGIN_VERIFY_SECRET. 없으면 nginx가 검사 없이 열리지 않도록 배포를 멈춘다, ADR-054),
#            Grafana 관리자 비밀번호(GRAFANA_ADMIN_PASSWORD. 없으면 Grafana가 기본 admin/admin으로 뜨지 않도록 배포를 멈춘다, ROC-142),
#            Slack Incoming Webhook 주소(SLACK_WEBHOOK_URL. 비면 알림 수신처 설정이 틀려 Grafana가 기동하지 못하므로 배포를 먼저 멈춘다, ROC-143)
REQUIRED_KEYS=(DB_URL DB_USERNAME DB_PASSWORD JWT_SECRET STORAGE_TYPE IMAGE_PUBLIC_BASE_URL S3_BUCKET S3_REGION ORIGIN_VERIFY_SECRET GRAFANA_ADMIN_PASSWORD SLACK_WEBHOOK_URL)

# 값 형식을 검사하는 키. nginx 설정 파일에 그대로 들어가므로 영문자·숫자 32~128자만 받는다(Terraform random_password 형식, nginx map_hash_bucket_size 256에 맞춘 상한).
# 따옴표·$·; 같은 문자가 설정을 깨거나 바꾸지 못하게 하고, 짧은 값을 막는다.
NGINX_SECRET_KEYS=(ORIGIN_VERIFY_SECRET ORIGIN_VERIFY_SECRET_NEXT)
NGINX_SECRET_PATTERN='^[A-Za-z0-9]{32,128}$'

# Grafana 관리자 비밀번호 형식(ROC-142). 값이 compose .env를 거치므로 따옴표·$·#·공백이 없어야 한다($는 compose가 변수로 읽고 #·공백은 주석이 된다).
# 12자 이상 128자 이하, 영문자·숫자와 + / = . _ - 만 받는다. openssl rand -base64 24 같은 값이 통과한다.
GRAFANA_PASSWORD_KEYS=(GRAFANA_ADMIN_PASSWORD)
GRAFANA_PASSWORD_PATTERN='^[A-Za-z0-9+/=._-]{12,128}$'

# Slack Incoming Webhook 주소 형식(ROC-143). 주소 자체가 비밀값이라 틀린 경우에도 값은 출력하지 않는다.
# https://hooks.slack.com/services/ 뒤에 영문자·숫자·/·_·-만 받는다(따옴표·공백·$·#은 .env와 Grafana 설정을 깨뜨린다).
SLACK_WEBHOOK_KEYS=(SLACK_WEBHOOK_URL)
SLACK_WEBHOOK_PATTERN='^https://hooks\.slack\.com/services/[A-Za-z0-9/_-]+$'

if [[ ! -f "$example_file" ]]; then
  echo "목록 파일이 없습니다: $example_file" >&2
  exit 2
fi

# 주석·빈 줄을 빼고 KEY= 형식의 키 이름만 모은다.
mapfile -t keys < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$example_file" | cut -d= -f1)

is_required() {
  local key="$1" required
  for required in "${REQUIRED_KEYS[@]}"; do
    [[ "$key" == "$required" ]] && return 0
  done
  return 1
}

missing_required=()
tmp_file="$(mktemp)"
trap 'rm -f "$tmp_file"' EXIT
chmod 600 "$tmp_file"

for key in "${keys[@]}"; do
  value="${!key-}"
  if [[ -z "$value" ]]; then
    if is_required "$key"; then
      missing_required+=("$key")
    else
      echo "경고: $key 값이 없어 건너뜁니다." >&2
    fi
    continue
  fi
  for secret_key in "${NGINX_SECRET_KEYS[@]}"; do
    if [[ "$key" == "$secret_key" && ! "$value" =~ $NGINX_SECRET_PATTERN ]]; then
      echo "오류: $key 값은 영문자·숫자만, 32~128자여야 합니다." >&2
      exit 1
    fi
  done
  for password_key in "${GRAFANA_PASSWORD_KEYS[@]}"; do
    if [[ "$key" == "$password_key" && ! "$value" =~ $GRAFANA_PASSWORD_PATTERN ]]; then
      echo "오류: $key 값은 영문자·숫자와 + / = . _ - 만, 12~128자여야 합니다." >&2
      exit 1
    fi
  done
  for slack_key in "${SLACK_WEBHOOK_KEYS[@]}"; do
    if [[ "$key" == "$slack_key" && ! "$value" =~ $SLACK_WEBHOOK_PATTERN ]]; then
      echo "오류: $key 값은 https://hooks.slack.com/services/ 로 시작하는 Slack Incoming Webhook 주소여야 합니다." >&2
      exit 1
    fi
  done
  if [[ "$value" == *$'\n'* ]]; then
    echo "오류: $key 값에 줄바꿈이 있습니다. .env 한 줄에 담을 수 없습니다." >&2
    exit 1
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp_file"
done

if [[ ${#missing_required[@]} -gt 0 ]]; then
  echo "오류: 필수 키가 비어 있습니다: ${missing_required[*]}" >&2
  exit 1
fi

mv "$tmp_file" "$output_file"
trap - EXIT
chmod 600 "$output_file"
echo "$output_file 생성 완료 (키 ${#keys[@]}개 중 $(wc -l < "$output_file")개 기록)"
