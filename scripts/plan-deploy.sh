#!/usr/bin/env bash
# GitHub Actions에서 실행한다. 이번 실행에서 배포할 서비스와 ref를 정해 GITHUB_OUTPUT 형식(key=value)으로 출력한다.
#   - 수동 실행(workflow_dispatch): SERVICES(all|backend|ai|frontend)로 고른 서비스
#   - 앱 레포 dispatch(repository_dispatch): client_payload에 ref가 있는 서비스만. 하나도 없으면 전부
#   - infra develop push: 전부(배포 구성이 바뀌었기 때문)
# ref가 비어 있으면 develop을 쓴다.
#
# 사용: EVENT=... SERVICES=... BACKEND_REF=... AI_REF=... FRONTEND_REF=... scripts/plan-deploy.sh >> "$GITHUB_OUTPUT"
# 출력
#   images=[{"service":"backend","ref":"..."}, ...]  이미지를 빌드할 서비스(backend·ai)
#   backend=true|false, ai=true|false, frontend=true|false
#   frontend_ref=...
set -euo pipefail

declare -A refs=(
  [backend]="${BACKEND_REF:-}"
  [ai]="${AI_REF:-}"
  [frontend]="${FRONTEND_REF:-}"
)
all=(backend ai frontend)
services=("${all[@]}")

# ref는 출력 한 줄에 그대로 들어가므로 공백·줄바꿈이 있으면 받지 않는다.
for service in "${all[@]}"; do
  if [[ "${refs[$service]}" =~ [[:space:]] ]]; then
    echo "오류: ${service} ref에 공백이나 줄바꿈이 있습니다." >&2
    exit 2
  fi
done

case "${EVENT:-}" in
  workflow_dispatch)
    case "${SERVICES:-all}" in
      all) ;;
      backend | ai | frontend) services=("$SERVICES") ;;
      *)
        echo "알 수 없는 서비스: $SERVICES" >&2
        exit 2
        ;;
    esac
    ;;
  repository_dispatch)
    picked=()
    for service in "${all[@]}"; do
      if [[ -n "${refs[$service]}" ]]; then
        picked+=("$service")
      fi
    done
    if [[ ${#picked[@]} -gt 0 ]]; then
      services=("${picked[@]}")
    fi
    ;;
esac

is_selected() {
  local target="$1" service
  for service in "${services[@]}"; do
    [[ "$service" == "$target" ]] && return 0
  done
  return 1
}

images='[]'
for service in "${all[@]}"; do
  ref="${refs[$service]:-develop}"
  if is_selected "$service"; then
    echo "$service=true"
    echo "배포: $service ($ref)" >&2
    if [[ "$service" != frontend ]]; then
      images="$(jq -c --arg service "$service" --arg ref "$ref" '. + [{service: $service, ref: $ref}]' <<< "$images")"
    fi
  else
    echo "$service=false"
  fi
done
echo "frontend_ref=${refs[frontend]:-develop}"
echo "images=$images"
