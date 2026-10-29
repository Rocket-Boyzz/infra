#!/usr/bin/env bash
# GitHub Actions에서 실행한다. SSM Run Command로 EC2에서 deploy/dev/deploy.sh를 실행하고,
# 끝날 때까지 기다린 뒤 서버의 실행 로그를 보여 준다. 실패하면 0이 아닌 값으로 끝난다.
# deploy.sh·compose.yaml·.env는 미리 <S3 경로>에 올려 둔다.
#
# 사용: scripts/remote-deploy.sh <EC2 인스턴스 ID> <S3 경로> <AWS 리전> <서비스> [확인 주소]
set -euo pipefail

if [[ $# -lt 4 || $# -gt 5 ]]; then
  echo "사용: $0 <EC2 인스턴스 ID> <S3 경로> <AWS 리전> <서비스> [확인 주소]" >&2
  exit 2
fi

instance_id="$1"
s3_prefix="$2"
region="$3"
service="$4"
check_url="${5:-}"

params="$(jq -n --arg prefix "$s3_prefix" --arg region "$region" --arg service "$service" --arg check "$check_url" '{commands: [
  "set -euo pipefail",
  "aws s3 cp --region \($region) --quiet \($prefix)/deploy.sh /tmp/deploy.sh",
  "bash /tmp/deploy.sh \($prefix) \($region) \($service) \($check)"
]}')"

command_id="$(aws ssm send-command \
  --region "$region" \
  --instance-ids "$instance_id" \
  --document-name AWS-RunShellScript \
  --comment "deploy-dev $service run ${GITHUB_RUN_ID:-local}" \
  --timeout-seconds 600 \
  --parameters "$params" \
  --query Command.CommandId --output text)"
echo "SSM command: $command_id"

status=Pending
for _ in $(seq 1 120); do
  sleep 5
  status="$(aws ssm get-command-invocation --region "$region" --command-id "$command_id" --instance-id "$instance_id" \
    --query Status --output text 2>/dev/null || echo Pending)"
  case "$status" in
    Pending | InProgress | Delayed) continue ;;
    *) break ;;
  esac
done

aws ssm get-command-invocation --region "$region" --command-id "$command_id" --instance-id "$instance_id" \
  --query '[StandardOutputContent, StandardErrorContent]' --output text || true
echo "결과: $status"
[[ "$status" == "Success" ]]
