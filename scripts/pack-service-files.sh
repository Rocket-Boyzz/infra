#!/usr/bin/env bash
# GitHub Actions에서 실행한다. 서비스의 추가 설정 파일(deploy/dev/<서비스>.files에 적힌 파일)을 tar.gz 하나로 묶는다.
# 서버 역할은 배포 버킷의 파일 목록을 볼 수 없어서(GetObject만 가능) 파일 이름을 서버가 알 필요가 없도록 하나로 묶어 보낸다.
# 묶음은 deploy.sh가 받아서 서버의 /opt/naeil-dev/<서비스>/config/ 아래에 푼다.
#
# 사용: scripts/pack-service-files.sh <서비스> <출력 파일>
#   예: scripts/pack-service-files.sh backend "$RUNNER_TEMP/backend.files.tgz"
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "사용: $0 <서비스> <출력 파일>" >&2
  exit 2
fi

service="$1"
output="$2"
base_dir="deploy/dev"
list_file="$base_dir/$service.files"

if [[ ! -f "$list_file" ]]; then
  echo "오류: $list_file 이 없습니다." >&2
  exit 1
fi

# '#' 뒤는 주석, 빈 줄은 건너뛴다. 묶음 밖으로 나가는 경로(절대 경로, ..)는 받지 않는다.
files=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [[ -z "$line" ]] && continue
  if [[ "$line" == /* || "$line" == *..* ]]; then
    echo "오류: $list_file 의 경로가 올바르지 않습니다: $line" >&2
    exit 1
  fi
  # 심볼릭 링크는 묶음 밖의 파일을 끌어들일 수 있으므로 파일과 상위 폴더 모두 받지 않는다.
  path_so_far="$base_dir"
  IFS=/ read -r -a parts <<< "$line"
  for part in "${parts[@]}"; do
    path_so_far="$path_so_far/$part"
    if [[ -L "$path_so_far" ]]; then
      echo "오류: $list_file 의 경로에 심볼릭 링크가 있습니다: $line" >&2
      exit 1
    fi
  done
  if [[ ! -f "$base_dir/$line" ]]; then
    echo "오류: $base_dir/$line 파일이 없습니다($list_file 에 적혀 있음)." >&2
    exit 1
  fi
  files+=("$line")
done < "$list_file"

if [[ ${#files[@]} -eq 0 ]]; then
  echo "오류: $list_file 에 파일이 하나도 없습니다." >&2
  exit 1
fi

# macOS tar는 확장 속성을 ._<파일명>으로 함께 넣는다. 서버에서 Grafana가 그 파일을 yaml로 읽다 멈추므로 끈다(리눅스 tar는 무시).
COPYFILE_DISABLE=1 tar -czf "$output" -C "$base_dir" "${files[@]}"
echo "묶음 $output: ${files[*]}"
