#!/usr/bin/env bash
# 계정 이관(docs/account-migration.md)용. AI 서버(EC2)에서 SSM 세션으로 실행한다(sudo).
# AI 서버가 이번 달 LLM 누적 비용을 적는 /app/var/ai_budget.json(compose 볼륨 ai_var, 서버에서는 naeil-dev-ai_ai_var)을 옮긴다.
# 파일에는 달과 누적 금액만 있고 비밀값은 없다.
#
# 사용:
#   sudo bash migrate-ai-budget.sh export            옛 AI 서버에서: 실행 중인 ai 컨테이너의 파일 내용을 그대로 출력한다.
#   sudo bash migrate-ai-budget.sh import <파일>     새 AI 서버에서: ai 컨테이너를 멈추고 볼륨의 파일을 <파일>로 바꾼 뒤 다시 시작한다.
#
# import는 ai 컨테이너가 이미 한 번 만들어져 있어야 한다(Deploy dev로 AI 서버를 먼저 배포). 값을 잘못 넣어도 서비스가 죽지 않고
# 상한 검사만 틀어지므로, 넣은 뒤 출력되는 파일 내용을 옛 서버 것과 비교한다.
set -euo pipefail

AI_PROJECT="naeil-dev-ai"
BUDGET_PATH="/app/var/ai_budget.json"

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# compose 파일 없이 레이블로 ai 컨테이너를 찾는다(멈춘 컨테이너 포함).
find_ai_container() {
  local cid
  cid="$(docker ps -aq --filter "label=com.docker.compose.project=$AI_PROJECT" --filter "label=com.docker.compose.service=ai" | head -n 1)"
  if [[ -z "$cid" ]]; then
    echo "오류: $AI_PROJECT 프로젝트의 ai 컨테이너가 없습니다. Deploy dev로 AI 서버를 먼저 배포하세요." >&2
    exit 1
  fi
  printf '%s' "$cid"
}

cmd_export() {
  local cid
  cid="$(find_ai_container)"
  docker exec "$cid" cat "$BUDGET_PATH"
  # 파일 끝에 줄바꿈이 없어도 터미널에서 복사하기 쉽게 한 줄 띄운다.
  echo
}

cmd_import() {
  local src="$1" cid image volume
  [[ -s "$src" ]] || { echo "오류: 파일이 없거나 비어 있습니다: $src" >&2; exit 1; }
  if command -v python3 > /dev/null; then
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$src" || { echo "오류: JSON 형식이 아닙니다: $src" >&2; exit 1; }
  fi

  cid="$(find_ai_container)"
  image="$(docker inspect -f '{{.Config.Image}}' "$cid")"
  volume="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/var"}}{{.Name}}{{end}}{{end}}' "$cid")"
  [[ -n "$volume" ]] || { echo "오류: ai 컨테이너에 $BUDGET_PATH 볼륨이 없습니다." >&2; exit 1; }

  echo "ai 컨테이너를 멈추고 볼륨 $volume 의 파일을 바꿉니다."
  docker stop "$cid" > /dev/null
  # ai 이미지의 사용자(app)로 써서 파일 소유자가 앱과 같게 한다. 임시 파일에 쓴 뒤 바꿔 반쯤 쓴 파일이 남지 않게 한다.
  docker run --rm -i --entrypoint sh -v "$volume:/app/var" "$image" \
    -c "cat > $BUDGET_PATH.tmp && mv $BUDGET_PATH.tmp $BUDGET_PATH" < "$src"
  docker start "$cid" > /dev/null

  echo "ai 컨테이너를 다시 시작했습니다. 볼륨의 파일 내용:"
  docker run --rm --entrypoint cat -v "$volume:/app/var:ro" "$image" "$BUDGET_PATH"
  echo
}

[[ $# -ge 1 ]] || usage
case "$1" in
  export)
    [[ $# -eq 1 ]] || usage
    cmd_export
    ;;
  import)
    [[ $# -eq 2 ]] || usage
    cmd_import "$2"
    ;;
  *) usage ;;
esac
