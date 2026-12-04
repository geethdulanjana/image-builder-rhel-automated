#!/usr/bin/env bash
# Run the pipeline on the builder through TAT and show the result.
# Needs tccli with credentials that may call tat:InvokeCommand / Describe*.
#   ./tat-invoke.sh <tke|cvm> [dry_run 0|1]
# COMMAND_ID and INSTANCE_ID come from `terraform output` (tat_command_id, builder_instance_id).
set -euo pipefail
VARIANT=${1:?usage: $0 <tke|cvm> [dry_run]}
DRY_RUN=${2:-1}
REGION=${REGION:-ap-singapore}
: "${COMMAND_ID:?set COMMAND_ID}"; : "${INSTANCE_ID:?set INSTANCE_ID}"

inv=$(tccli tat InvokeCommand --region "$REGION" --CommandId "$COMMAND_ID" \
  --InstanceIds "[\"$INSTANCE_ID\"]" \
  --Parameters "{\"variant\":\"$VARIANT\",\"dry_run\":\"$DRY_RUN\"}" | jq -r .InvocationId)
echo "invocation: $inv"
while :; do
  r=$(tccli tat DescribeInvocationTasks --region "$REGION" \
      --Filters "[{\"Name\":\"invocation-id\",\"Values\":[\"$inv\"]}]")
  st=$(jq -r '.InvocationTaskSet[0].TaskStatus' <<<"$r")
  echo "$(date +%T)  $st"
  case $st in
    SUCCESS|FAILED|TIMEOUT|TASK_TIMEOUT|CANCELLED|TERMINATED)
      jq -r '.InvocationTaskSet[0].TaskResult.Output // ""' <<<"$r" | base64 -d
      [[ $st == SUCCESS ]]; exit $? ;;
  esac
  sleep 20
done