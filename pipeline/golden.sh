#!/usr/bin/env bash
# Stages 3-5: build a golden image from a CIS base image. Runs on the builder CVM
# (TAT command <prefix>-run-golden). Design: docs/stage3-design.md
#
#   ./golden.sh <cvm-l2|cvm|tke> [base_image: latest|img-xxxxxxxx] [keep_on_fail: 0|1]
#
# Flow: RunInstances (temp CVM from the base image; Tencent Cloud Monitor installed by
# Tencent at launch and baked in; Cloud Security/CWP not installed, pending decision) -> wait for TAT agent and
# cloud-init -> stage3/NN-*.sh via TAT as root -> 80-scan.sh gate -> temp CVM uploads reports
# to COS (pre-signed PUT URLs) -> 90-cleanup.sh -> StopInstances -> CreateImage ->
# wait NORMAL -> TerminateInstances (always, unless keep_on_fail=1 after a failure).
#
# Environment (exported by the TAT command from Terraform):
#   REGION ZONE VPC_ID SUBNET_ID SG_ID KEY_ID COS_BUCKET
#   TAGS_JSON  JSON list of {"Key","Value"} (organisation tags)
#   GIT_COMMIT pipeline commit; INSTANCE_TYPE [SA5.MEDIUM4]; DISK_TYPE [CLOUD_BSSD]
#   DISK_GB [base image size]  temp CVM system disk; never smaller than the base image
#     (Tencent refuses that), e.g. 80 GB for the RHEL 10 base, 86 GB for the TKE base.
#   SKIP_STEPS ["10-disk"]  stage3 steps not run (space-separated names).
#     10-disk: the 80 GiB base already has its layout (no growpart / LV resize).
#     Add 25-satellite-client to skip Satellite registration.
#     Set SKIP_STEPS="" to run every step.
set -euo pipefail
export HOME=${HOME:-/root}
export PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:$PATH
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

VARIANT=${1:?usage: $0 <cvm-l2|cvm|tke> [latest|img-xxxxxxxx] [keep_on_fail 0|1]}
BASE=${2:-latest}
KEEP=${3:-0}
for v in REGION ZONE VPC_ID SUBNET_ID SG_ID KEY_ID COS_BUCKET; do
  [[ -n ${!v:-} ]] || { echo "ERROR: $v is not set" >&2; exit 2; }
done
INSTANCE_TYPE=${INSTANCE_TYPE:-SA5.MEDIUM4}
DISK_GB=${DISK_GB:-}                   # empty = base image size (set after the base lookup)
SKIP_STEPS=${SKIP_STEPS-10-disk}
DISK_TYPE=${DISK_TYPE:-CLOUD_BSSD}
TAGS_JSON=${TAGS_JSON:-[]}

case $VARIANT in
  cvm-l2) BASE_PREFIX=rhel10-cvm-cis-l2-; CIS=cis-l2; GOLD_PREFIX=rhel10.2-cvm-cis-l2-golden
          PROFILE=xccdf_org.ssgproject.content_profile_cis; DS=ssg-rhel10-ds.xml ;;
  cvm)    BASE_PREFIX=rhel10-cvm-cis-l1-; CIS=cis-l1; GOLD_PREFIX=rhel10.2-cvm-cis-l1-golden
          PROFILE=xccdf_org.ssgproject.content_profile_cis_server_l1; DS=ssg-rhel10-ds.xml ;;
  # TKE worker nodes: RHEL 9.8, CIS L2 base. Pass base_image=<img-id> unless the base
  # image name starts with rhel9-tke-cis-l2-.
  tke)    BASE_PREFIX=rhel9-tke-cis-l2-; CIS=cis-l2; GOLD_PREFIX=rhel9.8-tke-cis-l2-golden
          PROFILE=xccdf_org.ssgproject.content_profile_cis; DS=ssg-rhel9-ds.xml ;;
  *) echo "ERROR: variant must be cvm-l2, cvm or tke" >&2; exit 2 ;;
esac
ALLOWED_FILE=$DIR/stage3/allowed-failures-$VARIANT.txt
[[ -f $ALLOWED_FILE ]] || { echo "ERROR: missing $ALLOWED_FILE" >&2; exit 2; }
ALLOWED_B64=$(base64 -w0 "$ALLOWED_FILE")

# Satellite settings baked into the image (stage3/satellite-defaults.conf, no secrets in Git
# beyond the activation key name). Checked here so a placeholder cannot reach an image.
SAT_DEFAULTS_B64=""; SAT_CA_B64=""
if [[ " $SKIP_STEPS " != *" 25-satellite-client "* ]]; then
  # per-variant file first (e.g. satellite-defaults-tke.conf for a RHEL 9 activation key)
  SAT_FILE=$DIR/stage3/satellite-defaults-$VARIANT.conf
  [[ -f $SAT_FILE ]] || SAT_FILE=$DIR/stage3/satellite-defaults.conf
  echo "Satellite defaults: $(basename "$SAT_FILE")"
  [[ -f $SAT_FILE ]] || { echo "ERROR: missing $SAT_FILE" >&2; exit 2; }
  SAT_CLEAN=$(grep -vE '^[[:space:]]*(#|$)' "$SAT_FILE" || true)
  if grep -qvE '^[A-Z_]+=[A-Za-z0-9._-]*$' <<<"$SAT_CLEAN"; then
    echo "ERROR: $SAT_FILE: only KEY=VALUE lines with letters, digits and . _ - are allowed" >&2; exit 2
  fi
  for k in SATELLITE_FQDN SATELLITE_ORG SATELLITE_ACTIVATION_KEY; do
    v=$(sed -n "s/^$k=//p" <<<"$SAT_CLEAN" | tail -1)
    [[ -n $v && $v != CHANGE_ME ]] || { echo "ERROR: set $k in $SAT_FILE (or add 25-satellite-client to SKIP_STEPS)" >&2; exit 2; }
  done
  SAT_DEFAULTS_B64=$(printf '%s\n' "$SAT_CLEAN" | base64 -w0)
  # Satellite CA certificate from SSM (SATELLITE_CA_SECRET, version SATELLITE_CA_VERSION;
  # value = PEM of /var/www/html/pub/katello-server-ca.crt on the Satellite).
  : "${SATELLITE_CA_SECRET:?SATELLITE_CA_SECRET not set (exported by the run-golden TAT command)}"
  SATELLITE_CA_VERSION=${SATELLITE_CA_VERSION:-v1}
  [[ $SATELLITE_CA_VERSION =~ ^[A-Za-z0-9._-]+$ ]] || { echo "ERROR: invalid satellite_ca_version '$SATELLITE_CA_VERSION'" >&2; exit 2; }
  SAT_CA_PEM=$(tccli ssm GetSecretValue --use-cvm-role --region "$REGION" --SecretName "$SATELLITE_CA_SECRET" \
                 --VersionId "$SATELLITE_CA_VERSION" 2>/dev/null | jq -r '.SecretString // empty' | tr -d '\r' || true)
  [[ -n $SAT_CA_PEM ]] || { echo "ERROR: no value in SSM secret $SATELLITE_CA_SECRET version $SATELLITE_CA_VERSION (add the Satellite CA PEM there)" >&2; exit 2; }
  openssl x509 -noout >/dev/null 2>&1 <<<"$SAT_CA_PEM" || { echo "ERROR: SSM $SATELLITE_CA_SECRET/$SATELLITE_CA_VERSION is not a PEM certificate (include the BEGIN/END lines)" >&2; exit 2; }
  openssl x509 -noout -checkend 2592000 >/dev/null <<<"$SAT_CA_PEM" || { echo "ERROR: Satellite CA in SSM expires within 30 days" >&2; exit 2; }
  echo "Satellite CA from SSM $SATELLITE_CA_SECRET/$SATELLITE_CA_VERSION: $(openssl x509 -noout -subject -enddate -fingerprint -sha256 <<<"$SAT_CA_PEM" | tr '\n' ' ')"
  SAT_CA_B64=$(printf '%s\n' "$SAT_CA_PEM" | base64 -w0)
fi
log() { echo "$(date -u +%T)  $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
cvm() { tccli cvm "$1" --use-cvm-role --region "$REGION" "${@:2}"; }
tat() { tccli tat "$1" --use-cvm-role --region "$REGION" "${@:2}"; }
ids() { jq -cn --arg i "$1" '[$i]'; }

INSTANCE_ID=""; OK=0
cleanup() {
  [[ -n $INSTANCE_ID ]] || return 0
  if [[ $OK != 1 && $KEEP == 1 ]]; then
    log "keep_on_fail=1: temp CVM $INSTANCE_ID kept for debugging. Terminate it when done."
  else
    log "terminating temp CVM $INSTANCE_ID"
    cvm TerminateInstances --InstanceIds "$(ids "$INSTANCE_ID")" >/dev/null \
      || log "WARNING: terminate failed; remove $INSTANCE_ID by hand"
  fi
}
trap cleanup EXIT

# --- base image ---------------------------------------------------------------
if [[ $BASE == latest ]]; then
  BASE_ID=$(cvm DescribeImages --Filters '[{"Name":"image-type","Values":["PRIVATE_IMAGE"]}]' --Limit 100 \
    | jq -r --arg p "$BASE_PREFIX" '[.ImageSet[] | select((.ImageName | startswith($p)) and .ImageState == "NORMAL")]
                                    | sort_by(.CreatedTime) | last | .ImageId // empty')
else
  BASE_ID=$BASE
fi
[[ $BASE_ID == img-* ]] || die "no NORMAL base image found for prefix $BASE_PREFIX"
BASE_INFO=$(cvm DescribeImages --ImageIds "$(ids "$BASE_ID")")
BASE_NAME=$(jq -r '.ImageSet[0].ImageName // empty' <<<"$BASE_INFO")
BASE_GB=$(jq -r '.ImageSet[0].ImageSize // 0' <<<"$BASE_INFO")
[[ $BASE_GB =~ ^[0-9]+$ && $BASE_GB -gt 0 ]] || die "could not read the size of base image $BASE_ID"
if [[ -z $DISK_GB ]]; then
  DISK_GB=$BASE_GB
elif (( DISK_GB < BASE_GB )); then
  log "DISK_GB=$DISK_GB is smaller than the base image ($BASE_GB GB); using $BASE_GB"
  DISK_GB=$BASE_GB
fi
if [[ $BASE_NAME != "$BASE_PREFIX"* ]]; then
  # Allowed only when the image id is given explicitly (e.g. a Tencent-provided base
  # built from our hardened image with disk-encryption support). The scan gate decides.
  [[ $BASE == latest ]] && die "$BASE_ID ($BASE_NAME) is not a $VARIANT base image"
  log "WARNING: base $BASE_ID ($BASE_NAME) is not a pipeline base image; using it as given"
fi
BASE_VER=$(grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' <<<"$BASE_NAME" | head -1 || true)
[[ -n $BASE_VER ]] || BASE_VER=$BASE_ID
STAMP=$(date -u +%Y%m%d%H%M)
GOLD_NAME="$GOLD_PREFIX-${BASE_VER:-v0}-$STAMP"
RDIR=/opt/image-pipeline/reports/$GOLD_NAME
mkdir -p "$RDIR"
log "variant=$VARIANT base=$BASE_ID ($BASE_NAME) golden=$GOLD_NAME commit=${GIT_COMMIT:-unknown}"

TAGS=$(jq -c --arg b "$BASE_ID" --arg p "$CIS" --arg c "${GIT_COMMIT:-unknown}" --arg d "$(date -u +%FT%TZ)" \
  '. + [{Key:"BaseImage",Value:$b},{Key:"CISProfile",Value:$p},{Key:"GitCommit",Value:$c},
        {Key:"BuildDate",Value:$d},{Key:"Pipeline",Value:"golden-image"}]' <<<"$TAGS_JSON")

# --- temp CVM -----------------------------------------------------------------
log "launching temp CVM ($INSTANCE_TYPE, ${DISK_GB} GB, no public IP, Tencent Cloud Monitor ON (baked in), Cloud Security/CWP OFF (pending decision))"
INSTANCE_ID=$(cvm RunInstances \
  --InstanceChargeType POSTPAID_BY_HOUR \
  --Placement "$(jq -cn --arg z "$ZONE" '{Zone:$z}')" \
  --ImageId "$BASE_ID" --InstanceType "$INSTANCE_TYPE" \
  --SystemDisk "$(jq -cn --arg t "$DISK_TYPE" --argjson s "$DISK_GB" '{DiskType:$t,DiskSize:$s}')" \
  --VirtualPrivateCloud "$(jq -cn --arg v "$VPC_ID" --arg s "$SUBNET_ID" '{VpcId:$v,SubnetId:$s}')" \
  --InternetAccessible '{"InternetMaxBandwidthOut":0,"PublicIpAssigned":false}' \
  --SecurityGroupIds "$(ids "$SG_ID")" \
  --LoginSettings "$(jq -cn --arg k "$KEY_ID" '{KeyIds:[$k]}')" \
  --EnhancedService '{"SecurityService":{"Enabled":false},"MonitorService":{"Enabled":true},"AutomationService":{"Enabled":true}}' \
  --InstanceName "golden-tmp-$VARIANT-$STAMP" \
  --TagSpecification "$(jq -cn --argjson t "$TAGS" '[{ResourceType:"instance",Tags:$t}]')" \
  | jq -r '.InstanceIdSet[0] // empty')
[[ $INSTANCE_ID == ins-* ]] || die "RunInstances returned no instance id"
log "temp CVM $INSTANCE_ID"

for i in $(seq 1 60); do
  st=$(cvm DescribeInstances --InstanceIds "$(ids "$INSTANCE_ID")" | jq -r '.InstanceSet[0].InstanceState // "PENDING"')
  [[ $st == RUNNING ]] && break
  [[ $st == LAUNCH_FAILED ]] && die "instance launch failed"
  sleep 10
done
[[ $st == RUNNING ]] || die "instance not RUNNING after 10 min (state $st)"
IP=$(cvm DescribeInstances --InstanceIds "$(ids "$INSTANCE_ID")" | jq -r '.InstanceSet[0].PrivateIpAddresses[0]')
log "RUNNING, private IP $IP; waiting for the TAT agent"
for i in $(seq 1 90); do
  ag=$(tat DescribeAutomationAgentStatus --InstanceIds "$(ids "$INSTANCE_ID")" 2>/dev/null \
       | jq -r '.AutomationAgentSet[0].AgentStatus // empty' || true)
  [[ $ag == Online ]] && break
  sleep 10
done
[[ $ag == Online ]] || die "TAT agent not Online after 15 min"

# --- run a script on the temp CVM as root through TAT --------------------------
# tat_run <name> <file> [timeout] [extra env line]; prints the output; returns non-zero unless SUCCESS
tat_run() {
  local name=$1 file=$2 timeout=${3:-1800} extra=${4:-} content inv r st code out
  content=$({ printf '#!/bin/bash\n'
              printf 'export PROFILE=%q DS=%q ALLOWED_B64=%q\n' "$PROFILE" "$DS" "$ALLOWED_B64"
              [[ -n $extra ]] && printf '%s\n' "$extra"
              cat "$file"; } | base64 -w0)
  inv=$(tat RunCommand --Content "$content" --InstanceIds "$(ids "$INSTANCE_ID")" --CommandType SHELL \
        --Username root --WorkingDirectory /root --Timeout "$timeout" --CommandName "golden-$name" \
        | jq -r '.InvocationId // empty')
  [[ -n $inv ]] || { log "step $name: RunCommand failed"; return 1; }
  log "step $name: invocation $inv"
  local t0=$SECONDS last=0
  while :; do
    sleep 10
    r=$(tat DescribeInvocationTasks --HideOutput false \
          --Filters "$(jq -cn --arg i "$inv" '[{Name:"invocation-id",Values:[$i]}]')")
    st=$(jq -r '.InvocationTaskSet[0].TaskStatus // "PENDING"' <<<"$r")
    if (( SECONDS - t0 - last >= 60 )); then last=$((SECONDS - t0)); log "step $name: $st (${last}s)"; fi
    case $st in PENDING|DELIVERING|DELIVER_DELAYED|RUNNING|CANCELLING) continue ;; esac
    break
  done
  code=$(jq -r '.InvocationTaskSet[0].TaskResult.ExitCode // "?"' <<<"$r")
  out=$(jq -r '.InvocationTaskSet[0].TaskResult.Output // ""' <<<"$r" | base64 -d 2>/dev/null || true)
  echo "----- $name ($st, exit $code)"; echo "$out"; echo "-----"
  printf '%s\n' "$out" > "$RDIR/step-$name.log"
  [[ $st == SUCCESS ]]
}

log "waiting for cloud-init to finish (max 10 min)"
cat > "$RDIR/.wait.sh" <<'EOW'
timeout 600 cloud-init status --wait >/dev/null 2>&1; rc=$?
echo "cloud-init status --wait exit $rc (124 = still running after 10 min)"
cloud-init status --long 2>&1 || true
echo "== system state: $(systemctl is-system-running 2>&1)"
echo "== pending systemd jobs"; systemctl list-jobs --no-pager 2>&1 | head -20
echo "== failed units"; systemctl --failed --no-pager 2>&1 | head -20
echo "== cloud-init stage timing"; cloud-init analyze show 2>&1 | tail -30
echo "== cloud-init.log (last 40 lines)"; tail -40 /var/log/cloud-init.log 2>&1
echo "== package or network processes"; ps -eo pid,etimes,args | grep -E 'dnf|yum|rpm|curl|wget|cloud-init' | grep -v grep
[ "$rc" -ne 124 ] || { echo "ERROR: cloud-init did not finish in 10 min (see above)"; exit 1; }
exit 0
EOW
tat_run 00-wait "$RDIR/.wait.sh" 1200 || die "cloud-init did not finish (see step-00-wait.log above; use keep_on_fail=1 to inspect the temp CVM)"
rm -f "$RDIR/.wait.sh"

# Image identity for 25-satellite-client.sh (/etc/golden-image-release).
IDENT_ENV=$(printf 'export GOLD_NAME=%q BASE_ID=%q BASE_NAME=%q VARIANT=%q CIS=%q GIT_COMMIT=%q' \
  "$GOLD_NAME" "$BASE_ID" "$BASE_NAME" "$VARIANT" "$CIS" "${GIT_COMMIT:-unknown}")

for f in "$DIR"/stage3/[0-7][0-9]-*.sh; do
  name=$(basename "$f" .sh)
  if [[ " $SKIP_STEPS " == *" $name "* ]]; then log "step $name: skipped (SKIP_STEPS)"; continue; fi
  extra=""
  [[ $name == 25-satellite-client ]] && extra="$IDENT_ENV
$(printf 'export SATELLITE_DEFAULTS_B64=%q SATELLITE_CA_B64=%q' "$SAT_DEFAULTS_B64" "$SAT_CA_B64")"
  tat_run "$name" "$f" 3600 "$extra" || die "step $name failed"
done

SCAN_OK=1
tat_run 80-scan "$DIR/stage3/80-scan.sh" 3600 || SCAN_OK=0

# --- reports: temp CVM uploads them to COS with pre-signed PUT URLs ------------
# TAT output is capped at 24 KB, so the reports cannot come back that way. The
# builder signs one PUT URL per file (valid 1 h, that object only) and the temp CVM
# uploads with curl; it gets no credentials and no build user or SSH access is needed.
# The URLs are part of the TAT command content (kept in the TAT invocation history
# until they expire). The builder then downloads them as build evidence.
REPORTS=(summary.txt results.txt eval.txt results.xml report.html "$DS" ssg-version.txt)
UP=$RDIR/.upload.sh
{
  printf 'set -uo pipefail\ncd /root/scan || { echo "no /root/scan"; exit 1; }\nfail=0\n'
  printf 'while read -r f url; do\n'
  printf '  [ -f "$f" ] || { echo "missing $f"; fail=1; continue; }\n'
  printf '  if curl -fsS --retry 3 -m 600 -T "$f" -o /dev/null "$url"; then echo "uploaded $f"; else echo "upload failed: $f"; fail=1; fi\n'
  printf 'done <<'"'"'EOF'"'"'\n'
  for f in "${REPORTS[@]}"; do
    printf '%s %s\n' "$f" "$("$DIR/import-to-tencent.sh" presign-put "reports/$GOLD_NAME/$f" 3600)"
  done
  printf 'EOF\nexit $fail\n'
} > "$UP"
chmod 600 "$UP"
UPLOAD_OK=1
tat_run 81-upload-reports "$UP" 1800 || UPLOAD_OK=0
rm -f "$UP"
for f in "${REPORTS[@]}"; do
  "$DIR/import-to-tencent.sh" get "reports/$GOLD_NAME/$f" "$RDIR/$f" 2>/dev/null || UPLOAD_OK=0
done
if [[ $UPLOAD_OK == 1 ]]; then
  log "scan reports uploaded to COS and copied to $RDIR"
else
  log "WARNING: not all scan reports reached COS"
  [[ $SCAN_OK == 1 ]] && die "scan passed but reports are missing; not creating an image without evidence"
fi
for f in "$RDIR"/*; do
  [[ -f $f ]] && "$DIR/import-to-tencent.sh" put "$f" "reports/$GOLD_NAME/$(basename "$f")" >/dev/null
done
log "reports in cos://$COS_BUCKET/reports/$GOLD_NAME/"
[[ $SCAN_OK == 1 ]] || die "scan gate failed (see summary.txt in the reports)"

# --- cleanup, snapshot ----------------------------------------------------------
tat_run 90-cleanup "$DIR/stage3/90-cleanup.sh" 3600 || die "cleanup failed"

log "stopping temp CVM"
cvm StopInstances --InstanceIds "$(ids "$INSTANCE_ID")" --StopType SOFT_FIRST --StoppedMode KEEP_CHARGING >/dev/null
for i in $(seq 1 60); do
  st=$(cvm DescribeInstances --InstanceIds "$(ids "$INSTANCE_ID")" | jq -r '.InstanceSet[0].InstanceState')
  [[ $st == STOPPED ]] && break
  sleep 10
done
[[ $st == STOPPED ]] || die "instance not STOPPED after 10 min (state $st)"

log "CreateImage $GOLD_NAME"
GOLD_ID=$(cvm CreateImage --InstanceId "$INSTANCE_ID" --ImageName "$GOLD_NAME" \
  --ImageDescription "$CIS golden from $BASE_ID" \
  --TagSpecification "$(jq -cn --argjson t "$TAGS" '[{ResourceType:"image",Tags:$t}]')" \
  | jq -r '.ImageId // empty')
if [[ -z $GOLD_ID ]]; then
  sleep 20
  GOLD_ID=$(cvm DescribeImages --Filters "$(jq -cn --arg n "$GOLD_NAME" '[{Name:"image-name",Values:[$n]}]')" \
            | jq -r '.ImageSet[0].ImageId // empty')
fi
[[ $GOLD_ID == img-* ]] || die "CreateImage returned no image id"
for i in $(seq 1 120); do
  st=$(cvm DescribeImages --ImageIds "$(ids "$GOLD_ID")" | jq -r '.ImageSet[0].ImageState // "CREATING"')
  log "image $GOLD_ID: $st"
  [[ $st == NORMAL ]] && break
  [[ $st == CREATEFAILED ]] && die "CreateImage failed"
  sleep 30
done
[[ $st == NORMAL ]] || die "image not NORMAL after 60 min"

jq -n --arg g "$GOLD_ID" --arg n "$GOLD_NAME" --arg b "$BASE_ID" --arg bn "$BASE_NAME" --arg v "$VARIANT" \
  --arg c "${GIT_COMMIT:-unknown}" --arg s "$(head -2 "$RDIR/summary.txt" 2>/dev/null | tail -1)" \
  '{golden_image:$g,golden_name:$n,base_image:$b,base_name:$bn,variant:$v,commit:$c,scan:$s}' > "$RDIR/build.json"
"$DIR/import-to-tencent.sh" put "$RDIR/build.json" "reports/$GOLD_NAME/build.json" >/dev/null
OK=1
log "GOLDEN IMAGE READY: $GOLD_ID ($GOLD_NAME)"
