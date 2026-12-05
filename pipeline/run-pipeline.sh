#!/usr/bin/env bash
# Entry point for TAT (or a shell). Fetches the Red Hat offline token from SSM
# using the builder's CAM role, then runs the Ansible playbook. The token is only
# held in this process's environment. It is never printed or written to disk.
#
#   ./run-pipeline.sh <tke|cvm|cvm-l2> [dry_run: 0|1] [os_type] [os_version]
#   os_type/os_version: Tencent import OS name/version; "default" keeps the playbook value
#
# Settings (environment, with defaults):
#   COS_BUCKET        rhel-img-pipeline-1452370164
#   RH_TOKEN_SECRET   rhel-img-pipeline-rh-offline-token   (SSM secret name)
#   RH_TOKEN_VERSION  v1
#   REGION            ap-singapore
set -euo pipefail
export HOME=${HOME:-/root}
export PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:$PATH

VARIANT=${1:?usage: $0 <tke|cvm> [dry_run 0|1]}
DRY_RUN=${2:-0}
[[ ${3:-default} != default ]] && export OS_TYPE=$3
[[ ${4:-default} != default ]] && export OS_VERSION=$4
export COS_BUCKET=${COS_BUCKET:-rhel-img-pipeline-1452370164}
REGION=${REGION:-ap-singapore}
RH_TOKEN_SECRET=${RH_TOKEN_SECRET:-rhel-img-pipeline-rh-offline-token}
RH_TOKEN_VERSION=${RH_TOKEN_VERSION:-v1}
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
META=http://metadata.tencentyun.com/latest/meta-data/cam/security-credentials

[[ $VARIANT == tke || $VARIANT == cvm || $VARIANT == cvm-l2 ]] || { echo "variant must be tke, cvm or cvm-l2" >&2; exit 2; }
[[ $DRY_RUN == 0 || $DRY_RUN == 1 ]] || { echo "dry_run must be 0 or 1" >&2; exit 2; }

curl -fsS -m 5 "$META/" >/dev/null || { echo "no CAM role attached to this CVM" >&2; exit 1; }

RH_OFFLINE_TOKEN=$(tccli ssm GetSecretValue --use-cvm-role --region "$REGION" \
  --SecretName "$RH_TOKEN_SECRET" --VersionId "$RH_TOKEN_VERSION" | jq -r .SecretString)
[[ ${#RH_OFFLINE_TOKEN} -gt 100 ]] || { echo "token from SSM is empty or too short" >&2; exit 1; }
export RH_OFFLINE_TOKEN

# Optional tmpadmin password hash (enables sudo on test images). Never printed.
if [[ -n ${TMPADMIN_PW_SECRET:-} ]]; then
  TMPADMIN_PW_HASH=$(tccli ssm GetSecretValue --use-cvm-role --region "$REGION" \
    --SecretName "$TMPADMIN_PW_SECRET" --VersionId v1 2>/dev/null | jq -r '.SecretString // empty' || true)
  if [[ $TMPADMIN_PW_HASH == '$6$'* ]]; then
    export TMPADMIN_PW_HASH
    echo "tmpadmin password: SHA-512 hash loaded from SSM (sudo will work)"
  else
    unset TMPADMIN_PW_HASH
    echo "WARNING: no valid \$6\$ hash in SSM secret $TMPADMIN_PW_SECRET (v1); tmpadmin will have no password, no sudo" >&2
  fi
fi

# GRUB boot loader password hash (CIS). Never printed.
if [[ -n ${GRUB2_PW_SECRET:-} ]]; then
  GRUB2_PW_HASH=$(tccli ssm GetSecretValue --use-cvm-role --region "$REGION" \
    --SecretName "$GRUB2_PW_SECRET" --VersionId v1 2>/dev/null | jq -r '.SecretString // empty' || true)
  if [[ $GRUB2_PW_HASH == grub.pbkdf2.sha512.* ]]; then
    export GRUB2_PW_HASH
    echo "GRUB password hash loaded from SSM (used only if the request contains __GRUB2_USER_CFG__; not used now, exception E-03)"
  else
    unset GRUB2_PW_HASH
    echo "WARNING: no valid grub.pbkdf2.sha512 hash in SSM secret $GRUB2_PW_SECRET (v1); image will have no GRUB password" >&2
  fi
fi

if [[ -n ${TMPADMIN_SSH_KEY:-} ]]; then
  echo "tmpadmin login: key ${TMPADMIN_SSH_KEY:0:20}... (private key in SSM)"
else
  echo "WARNING: TMPADMIN_SSH_KEY not set, image will have no tmpadmin login" >&2
fi

chmod -R go-w "$DIR"
sed -i 's/\r$//' "$DIR"/*.sh 2>/dev/null || true
find "$DIR/files" -type f -exec sed -i 's/\r$//' {} + 2>/dev/null || true
chmod +x "$DIR"/*.sh

install -d -m 0750 /var/log/image-pipeline
LOG=/var/log/image-pipeline/$(date +%Y%m%d-%H%M%S)-$VARIANT.log
echo "variant=$VARIANT dry_run=$DRY_RUN os_type=${OS_TYPE:-default} os_version=${OS_VERSION:-default} log=$LOG"
cd "$DIR/ansible"
ansible-playbook -i localhost, site.yml -e "variant=$VARIANT" -e "dry_run=$DRY_RUN" 2>&1 | tee "$LOG"