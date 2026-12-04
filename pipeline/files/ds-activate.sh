#!/usr/bin/env bash
set -euo pipefail

ENV_FILE=/etc/sysconfig/ds-activation
DONE=/var/lib/ds-activation.done

[ -f "$DONE" ] && exit 0
if [ ! -r "$ENV_FILE" ]; then
  echo "ds-activate: $ENV_FILE not found, skipping activation"
  exit 0
fi

# shellcheck disable=SC1090
. "$ENV_FILE"

/opt/ds_agent/dsa_control -r || true
/opt/ds_agent/dsa_control -a "$DS_MANAGER_URL" \
  "tenantID:${DS_TENANT_ID}" "token:${DS_TOKEN}" \
  ${DS_POLICY_ID:+"policyid:${DS_POLICY_ID}"}

touch "$DONE"
