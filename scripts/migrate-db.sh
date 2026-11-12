#!/usr/bin/env bash
# 계정 이관(docs/account-migration.md)용. backend 서버(EC2)에서 SSM 세션으로 실행한다(sudo).
# RDS 접속 정보는 서버의 .env(기본 /opt/naeil-dev/backend/.env)에서 읽고, 클라이언트는 postgres 컨테이너로 돌린다
# (서버에 psql을 설치하지 않는다. RDS 메이저 버전과 같은 17 클라이언트가 필요하다).
#
# 사용:
#   sudo bash migrate-db.sh dump    <덤프 파일>   옛 계정 서버에서: DB 전체를 pg_dump -Fc로 파일에 담는다.
#                                                 함께 <덤프>.counts(테이블별 행 수), <덤프>.source(원본 호스트·DB), <덤프>.sha256을 만든다.
#   sudo bash migrate-db.sh restore <덤프 파일>   새 계정 서버에서만: 덤프를 pg_restore --clean --if-exists --no-owner --no-privileges로 새 RDS에 넣고 행 수를 확인한다.
#   sudo bash migrate-db.sh counts                현재 연결된 DB의 테이블별 행 수만 출력한다.
#
# restore의 안전장치(옛 RDS를 --clean으로 덮어쓰는 사고를 막는다):
#   - 대상 호스트가 <덤프>.source의 원본 호스트와 같으면 무조건 거부한다. .source·.sha256이 없어도 거부한다.
#   - EXPECT_DB_HOST에 새 RDS 호스트 이름을 주어야 한다(새 계정 terraform output의 db_url에서 얻은 값). 대상 호스트와 다르면 거부한다.
#     주지 않으면 대상 호스트 이름을 그대로 입력하게 한다. 건너뛰는 방법은 없다.
#   - 대상 DB에 사용자 테이블 행이 하나라도 있으면 FORCE=1 없이는 거부한다(최종 복원은 FORCE=1).
#   - 대상에 덤프에 없는 테이블이 있으면 거부한다(backend가 더 새 버전으로 먼저 떠서 Flyway가 테이블을 더 만든 경우).
#     확장(extension)이 만든 테이블처럼 덤프 목차에 없는 것이 정상일 때만 ALLOW_EXTRA_TABLES=1로 넘어간다.
#
# 환경변수(모두 선택, 표시한 것 제외):
#   EXPECT_DB_HOST  restore 대상으로 기대하는 RDS 호스트 이름
#   FORCE           1이면 대상 DB에 데이터가 있어도 restore한다
#   ALLOW_EXTRA_TABLES  1이면 덤프에 없는 대상 테이블이 있어도 restore한다
#   ENV_FILE   접속 정보를 읽을 .env 경로(기본 /opt/naeil-dev/backend/.env)
#   DB_URL, DB_USERNAME, DB_PASSWORD   .env 대신 직접 넘길 때(새 서버에 아직 .env가 없을 때). 이미 있는 값이 .env보다 우선한다.
#   PG_IMAGE   클라이언트 이미지(기본 public.ecr.aws/docker/library/postgres:17. Docker Hub 제한을 피하려고 ECR Public 미러를 쓴다)
#   PGSSLMODE  기본 require(RDS는 PostgreSQL 15 이상에서 SSL을 강제한다)
#
# - 비밀값(DB 비밀번호)은 출력하지 않는다. 접속 대상(호스트·DB 이름)과 테이블 이름·행 수만 출력한다.
# - 덤프에는 개인정보가 든다. 이관이 끝나면 서버·S3·내려받은 PC에서 지운다.
set -euo pipefail

ENV_FILE="${ENV_FILE:-/opt/naeil-dev/backend/.env}"
PG_IMAGE="${PG_IMAGE:-public.ecr.aws/docker/library/postgres:17}"
BACKEND_PROJECT="naeil-dev-backend"

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

die() {
  echo "오류: $*" >&2
  exit 1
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
    die "DB_URL·DB_USERNAME·DB_PASSWORD를 찾지 못했습니다($ENV_FILE 또는 환경변수)."
  fi
  # jdbc:postgresql://호스트[:포트]/DB이름[?옵션]
  if [[ ! "$DB_URL" =~ ^jdbc:postgresql://([^:/?]+)(:([0-9]+))?/([^?]+) ]]; then
    die "DB_URL 형식을 읽지 못했습니다(jdbc:postgresql://호스트:포트/DB이름 이어야 합니다)."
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

# trap에서 쓰므로 함수 밖에 둔다.
tmp=""
counts_tmp=""
restored=""
current=""
rc=0

cleanup() {
  rm -f "$tmp" "$counts_tmp" "$restored" "$current"
}
trap cleanup EXIT

cmd_dump() {
  local out="$1" dir base
  for f in "$out" "$out.counts" "$out.source" "$out.sha256"; do
    [[ ! -e "$f" ]] || die "이미 있는 파일입니다: $f"
  done
  load_connection
  describe_target
  umask 077
  tmp="$out.partial"
  counts_tmp="$out.counts.partial"
  rm -f "$tmp" "$counts_tmp"

  # 덤프 도중에도 backend가 쓸 수 있지만 pg_dump는 시작 시점의 일관된 스냅샷을 만든다.
  pg pg_dump -Fc > "$tmp"
  [[ -s "$tmp" ]] || die "덤프가 비어 있습니다."
  # 덤프가 읽히는지 목차로 확인한다.
  echo "덤프 목차 항목 수: $(pg pg_restore --list < "$tmp" | grep -vc '^;')"

  # 행 수 기록이 실패하면(빈 결과 포함) 덤프도 쓰지 않는다. 빈 .counts가 남으면 복원 확인이 무의미해진다.
  print_counts > "$counts_tmp"
  [[ -s "$counts_tmp" ]] || die "테이블별 행 수를 읽지 못했습니다."

  mv "$tmp" "$out"
  mv "$counts_tmp" "$out.counts"
  printf 'host=%s\nport=%s\ndb=%s\n' "$PGHOST" "$PGPORT" "$PGDATABASE" > "$out.source"
  dir="$(dirname "$out")"
  base="$(basename "$out")"
  (cd "$dir" && sha256sum "$base" > "$base.sha256")

  echo "덤프 완료: $out ($(du -h "$out" | cut -f1))"
  echo "sha256: $(cut -d' ' -f1 "$out.sha256")"
  echo "테이블별 행 수 기록: $out.counts ($(wc -l < "$out.counts")개 테이블), 원본 기록: $out.source"
  echo "옮길 파일 4개: $base, $base.counts, $base.source, $base.sha256"
}

cmd_restore() {
  local dump="$1" src_host typed total ntables dump_tables target_tables extra
  [[ -s "$dump" ]] || die "덤프 파일이 없거나 비어 있습니다: $dump"
  for f in "$dump.source" "$dump.sha256" "$dump.counts"; do
    [[ -s "$f" ]] || die "$f 가 없습니다. 덤프를 만든 서버에서 4개 파일(덤프, .counts, .source, .sha256)을 함께 옮기세요."
  done

  # 전송 중 깨지거나 다른 파일이 섞이지 않았는지 확인한다.
  (cd "$(dirname "$dump")" && sha256sum -c --status "$(basename "$dump").sha256") \
    || die "덤프의 sha256이 맞지 않습니다. 다시 내려받으세요."
  echo "확인: 덤프 sha256 일치"

  load_connection

  # 대상이 덤프를 만든 원본 RDS와 같으면 --clean이 원본을 지운다. 어떤 경우에도 막는다.
  src_host="$(sed -n 's/^host=//p' "$dump.source" | head -n 1)"
  [[ -n "$src_host" ]] || die "$dump.source 에서 원본 호스트를 읽지 못했습니다."
  if [[ "$PGHOST" == "$src_host" ]]; then
    die "대상 RDS($PGHOST)가 덤프를 만든 원본 RDS와 같습니다. restore는 새 계정 서버에서만 실행하세요. 거부합니다."
  fi

  # backend가 붙어 있으면 --clean이 테이블 잠금 때문에 멈추거나, 복원 도중 쓰기가 섞인다.
  if [[ -n "$(docker ps -q --filter "label=com.docker.compose.project=$BACKEND_PROJECT" --filter "label=com.docker.compose.service=backend")" ]]; then
    die "backend 컨테이너가 실행 중입니다. 먼저 멈추세요: cd /opt/naeil-dev/backend && sudo docker compose stop backend"
  fi

  describe_target
  echo "덤프 원본 호스트: $src_host"

  # 대상 확인. EXPECT_DB_HOST는 새 계정의 terraform output에서 얻은 값이라, 잘못된 서버·잘못된 .env에서는 일치하지 않는다.
  if [[ -n "${EXPECT_DB_HOST:-}" ]]; then
    [[ "$EXPECT_DB_HOST" == "$PGHOST" ]] || die "대상 호스트($PGHOST)가 EXPECT_DB_HOST와 다릅니다. 서버와 .env를 확인하세요."
  else
    echo "위 대상 DB의 같은 이름 객체를 지우고 덮어씁니다. 새 계정 RDS가 맞으면 대상 호스트 이름을 그대로 입력하세요."
    read -r typed
    [[ "$typed" == "$PGHOST" ]] || die "입력한 이름이 대상 호스트와 다릅니다. 취소했습니다."
  fi

  # 대상 DB의 현재 상태. 데이터가 있으면 FORCE=1 없이는 덮어쓰지 않는다.
  current="$(mktemp)"
  print_counts > "$current"
  ntables="$(wc -l < "$current")"
  total="$(awk -F'|' '{s += $2} END {print s + 0}' "$current")"
  echo "대상 DB 현재 상태: 사용자 테이블 ${ntables}개, 행 합계 ${total}"
  if [[ "$total" -gt 0 && "${FORCE:-}" != "1" ]]; then
    die "대상 DB에 데이터가 있습니다. 덮어쓸 것이 맞으면(최종 복원) FORCE=1을 붙여 다시 실행하세요."
  fi

  # 대상에 덤프에 없는 테이블이 있으면 --clean이 지우지 못해 남고, Flyway가 이미 있는 테이블을 다시 만들려다 실패한다.
  dump_tables="$(pg pg_restore --list < "$dump" | awk '$4 == "TABLE" && $5 != "DATA" && $5 != "ATTACH" {print $5 "." $6}' | sort -u)"
  target_tables="$(cut -d'|' -f1 "$current" | sort -u)"
  extra="$(comm -13 <(printf '%s\n' "$dump_tables") <(printf '%s\n' "$target_tables") | sed '/^$/d')"
  if [[ -n "$extra" && "${ALLOW_EXTRA_TABLES:-}" != "1" ]]; then
    echo "오류: 대상 DB에 덤프에 없는 테이블이 있습니다:" >&2
    printf '  %s\n' $extra >&2
    die "backend가 덤프보다 새 버전으로 먼저 떠서 Flyway가 만든 테이블일 수 있습니다. 옛 환경과 같은 커밋으로 다시 배포했는지 확인하세요. 확장이 만든 테이블처럼 정상이면 ALLOW_EXTRA_TABLES=1로 실행합니다."
  fi

  # 종료 코드 1은 일부 항목에서 오류를 만났지만 끝까지 진행했다는 뜻이다(pg_restore는 오류 개수를 센다). 아래 행 수 비교로 판단한다.
  pg pg_restore -d "$PGDATABASE" --clean --if-exists --no-owner --no-privileges < "$dump" || rc=$?
  if [[ $rc -ne 0 ]]; then
    echo "경고: pg_restore가 종료 코드 $rc로 끝났습니다(1은 일부 항목 오류를 무시하고 끝났다는 뜻). 위 오류 메시지를 확인하세요." >&2
  fi

  restored="$(mktemp)"
  print_counts > "$restored"
  echo "복원 뒤 테이블별 행 수(테이블|행 수):"
  cat "$restored"

  if diff -q "$dump.counts" "$restored" > /dev/null; then
    echo "확인: 덤프 시점의 행 수와 모두 일치합니다."
  else
    echo "경고: 덤프 시점의 행 수와 다릅니다(왼쪽 덤프 시점, 오른쪽 복원 뒤). 옛 backend가 쓰는 중이던 1차에서는 조금 다를 수 있고, backend를 멈춘 최종 복원에서는 같아야 합니다:" >&2
    diff "$dump.counts" "$restored" >&2 || true
    rc=1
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
