#!/usr/bin/env bash
# 계정 이관(docs/account-migration.md)용. backend 서버(EC2)에서 SSM 세션으로 실행한다(sudo).
# RDS 접속 정보는 서버의 .env(기본 /opt/naeil-dev/backend/.env)에서 읽고, 클라이언트는 postgres 컨테이너로 돌린다
# (서버에 psql을 설치하지 않는다. RDS 메이저 버전과 같은 17 클라이언트가 필요하다).
#
# 사용:
#   sudo bash migrate-db.sh dump    <덤프 파일>   옛 계정 서버에서: DB 전체를 pg_dump -Fc로 파일에 담고, 테이블별 행 수(<덤프 파일>.counts)를 함께 남긴다.
#   sudo bash migrate-db.sh restore <덤프 파일>   새 계정 서버에서: 덤프를 pg_restore --clean --if-exists --no-owner --no-privileges로 새 RDS에 넣고 행 수를 확인한다.
#   sudo bash migrate-db.sh counts                현재 연결된 DB의 테이블별 행 수만 출력한다.
#
# 환경변수(모두 선택):
#   ENV_FILE   접속 정보를 읽을 .env 경로(기본 /opt/naeil-dev/backend/.env)
#   DB_URL, DB_USERNAME, DB_PASSWORD   .env 대신 직접 넘길 때(새 서버에 아직 .env가 없을 때). 이미 있는 값이 .env보다 우선한다.
#   PG_IMAGE   클라이언트 이미지(기본 public.ecr.aws/docker/library/postgres:17. Docker Hub 제한을 피하려고 ECR Public 미러를 쓴다)
#   PGSSLMODE  기본 require(RDS는 PostgreSQL 15 이상에서 SSL을 강제한다)
#   ASSUME_YES 1이면 restore의 확인 질문을 건너뛴다
#
# - 비밀값(DB 비밀번호)은 출력하지 않는다. 접속 대상(호스트·DB 이름)과 테이블 이름·행 수만 출력한다.
# - restore는 --clean으로 대상 DB의 같은 이름 객체를 지운다. 새 계정 RDS에만 실행한다.
# - 덤프에는 개인정보가 든다. 이관이 끝나면 서버·S3·내려받은 PC에서 지운다.
set -euo pipefail

ENV_FILE="${ENV_FILE:-/opt/naeil-dev/backend/.env}"
PG_IMAGE="${PG_IMAGE:-public.ecr.aws/docker/library/postgres:17}"
BACKEND_PROJECT="naeil-dev-backend"

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# .env에서 KEY=값 한 줄의 값을 꺼낸다. source하지 않는다(값에 특수문자가 있어도 셸이 해석하지 않게).
env_value() {
  [[ -f "$ENV_FILE" ]] || return 0
  grep -E "^$1=" "$ENV_FILE" | head -n 1 | cut -d= -f2- || true
}

load_connection() {
  DB_URL="${DB_URL:-$(env_value DB_URL)}"
  DB_USERNAME="${DB_USERNAME:-$(env_value DB_USERNAME)}"
  DB_PASSWORD="${DB_PASSWORD:-$(env_value DB_PASSWORD)}"

  if [[ -z "$DB_URL" || -z "$DB_USERNAME" || -z "$DB_PASSWORD" ]]; then
    echo "오류: DB_URL·DB_USERNAME·DB_PASSWORD를 찾지 못했습니다($ENV_FILE 또는 환경변수)." >&2
    exit 1
  fi
  # jdbc:postgresql://호스트[:포트]/DB이름[?옵션]
  if [[ ! "$DB_URL" =~ ^jdbc:postgresql://([^:/?]+)(:([0-9]+))?/([^?]+) ]]; then
    echo "오류: DB_URL 형식을 읽지 못했습니다(jdbc:postgresql://호스트:포트/DB이름 이어야 합니다)." >&2
    exit 1
  fi
  export PGHOST="${BASH_REMATCH[1]}"
  export PGPORT="${BASH_REMATCH[3]:-5432}"
  export PGDATABASE="${BASH_REMATCH[4]}"
  export PGUSER="$DB_USERNAME"
  export PGPASSWORD="$DB_PASSWORD"
  export PGSSLMODE="${PGSSLMODE:-require}"
}

# 컨테이너로 PostgreSQL 클라이언트를 실행한다. 접속 정보는 인자가 아니라 환경변수로 넘겨 ps에 비밀번호가 보이지 않게 한다.
pg() {
  docker run --rm -i \
    -e PGHOST -e PGPORT -e PGDATABASE -e PGUSER -e PGPASSWORD -e PGSSLMODE \
    "$PG_IMAGE" "$@"
}

describe_target() {
  echo "대상: 호스트 $PGHOST, 포트 $PGPORT, DB $PGDATABASE, 서버 버전 $(pg psql -X -At -c 'show server_version')"
}

# 사용자 테이블의 정확한 행 수를 "스키마.테이블|행 수" 줄로 출력한다. 값(데이터)은 읽지 않는다.
print_counts() {
  pg psql -X -At -v ON_ERROR_STOP=1 <<'SQL'
select format('select %L, count(*) from %I.%I', schemaname || '.' || relname, schemaname, relname)
from pg_stat_user_tables
order by schemaname, relname
\gexec
SQL
}

tmp=""
restored=""
rc=0

cmd_dump() {
  local out="$1"
  [[ ! -e "$out" ]] || { echo "오류: 이미 있는 파일입니다: $out" >&2; exit 1; }
  load_connection
  describe_target
  umask 077
  tmp="$out.partial"
  rm -f "$tmp"
  trap 'rm -f "$tmp"' EXIT
  # 덤프 도중에도 backend가 쓸 수 있지만 pg_dump는 시작 시점의 일관된 스냅샷을 만든다.
  pg pg_dump -Fc > "$tmp"
  [[ -s "$tmp" ]] || { echo "오류: 덤프가 비어 있습니다." >&2; exit 1; }
  # 덤프가 읽히는지 목차로 확인한다.
  echo "덤프 목차 항목 수: $(pg pg_restore --list < "$tmp" | grep -vc '^;')"
  mv "$tmp" "$out"
  trap - EXIT
  print_counts > "$out.counts"
  echo "덤프 완료: $out ($(du -h "$out" | cut -f1), sha256 $(sha256sum "$out" | cut -d' ' -f1))"
  echo "테이블별 행 수 기록: $out.counts ($(wc -l < "$out.counts")개 테이블)"
}

cmd_restore() {
  local dump="$1"
  [[ -s "$dump" ]] || { echo "오류: 덤프 파일이 없거나 비어 있습니다: $dump" >&2; exit 1; }
  load_connection

  # backend가 붙어 있으면 --clean이 테이블 잠금 때문에 멈추거나, 복원 도중 쓰기가 섞인다.
  if [[ -n "$(docker ps -q --filter "label=com.docker.compose.project=$BACKEND_PROJECT" --filter "label=com.docker.compose.service=backend")" ]]; then
    echo "오류: backend 컨테이너가 실행 중입니다. 먼저 멈추세요: cd /opt/naeil-dev/backend && sudo docker compose stop backend" >&2
    exit 1
  fi

  describe_target
  if [[ "${ASSUME_YES:-}" != "1" ]]; then
    echo "위 DB의 같은 이름 객체를 지우고($dump)로 덮어씁니다. 새 계정 RDS가 맞으면 yes를 입력하세요."
    read -r answer
    [[ "$answer" == "yes" ]] || { echo "취소했습니다." >&2; exit 1; }
  fi

  # 일부 항목 오류(예: 이미 있는 확장)가 있어도 끝까지 진행한 뒤, 아래 행 수 비교로 판단한다.
  pg pg_restore -d "$PGDATABASE" --clean --if-exists --no-owner --no-privileges < "$dump" || rc=$?
  if [[ $rc -ne 0 ]]; then
    echo "경고: pg_restore가 종료 코드 $rc로 끝났습니다. 위 오류 메시지를 확인하세요." >&2
  fi

  restored="$(mktemp)"
  trap 'rm -f "$restored"' EXIT
  print_counts > "$restored"
  echo "복원 뒤 테이블별 행 수(테이블|행 수):"
  cat "$restored"

  if [[ -f "$dump.counts" ]]; then
    if diff -q "$dump.counts" "$restored" > /dev/null; then
      echo "확인: 덤프 시점의 행 수와 모두 일치합니다."
    else
      echo "경고: 덤프 시점의 행 수와 다릅니다(왼쪽 덤프 시점, 오른쪽 복원 뒤). 옛 backend가 쓰는 중이던 1차에서는 조금 다를 수 있고, backend를 멈춘 최종 복원에서는 같아야 합니다:" >&2
      diff "$dump.counts" "$restored" >&2 || true
      rc=1
    fi
  else
    echo "참고: $dump.counts가 없어 자동 비교는 하지 않았습니다. 옛 서버의 'migrate-db.sh counts' 결과와 직접 비교하세요."
  fi
  exit "$rc"
}

[[ $# -ge 1 ]] || usage
case "$1" in
  dump)
    [[ $# -eq 2 ]] || usage
    cmd_dump "$2"
    ;;
  restore)
    [[ $# -eq 2 ]] || usage
    cmd_restore "$2"
    ;;
  counts)
    [[ $# -eq 1 ]] || usage
    load_connection
    describe_target
    print_counts
    ;;
  *) usage ;;
esac
