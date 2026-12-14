#!/usr/bin/env bash
# Stage 2: upload a qcow2 to COS and import it as a Tencent CVM custom image.
# Runs on the builder CVM. tccli uses the CAM role (--use-cvm-role); coscli gets
# temporary role keys from instance metadata. Nothing is
# written to disk except a 0600 temp coscli config in /dev/shm, removed on exit.
#
# Usage:
#   ./import-to-tencent.sh check-os
#   ./import-to-tencent.sh upload <file.qcow2>
#   ./import-to-tencent.sh put    <file> <cos-key>   # any file, e.g. scan reports
#   ./import-to-tencent.sh get    <cos-key> <file>   # download one object
#   ./import-to-tencent.sh presign-put <cos-key> [seconds]  # pre-signed PUT URL (stdout)
#   ./import-to-tencent.sh import <file.qcow2>      # ImportImage (needs upload first)
#   ./import-to-tencent.sh wait   <image-name>
#   ./import-to-tencent.sh run    <file.qcow2>      # check-os + upload + import + wait
#
# Environment (defaults in brackets):
#   COS_BUCKET   full bucket name incl. appid, e.g. rhel-img-pipeline-1452370164  (required)
#   REGION       [ap-singapore]     must equal the bucket region
#   OS_TYPE      [Redhat]           must appear in `check-os` output
#   OS_VERSION   [9]                e.g. 9 or 10
#   ARCH         [x86_64]
#   BOOT_MODE    ["Legacy BIOS"]    or UEFI
#   LICENSE_TYPE [BYOL]             or TencentCloud
#   COS_PREFIX   [images]
#   IMAGE_NAME   [<file>-<timestamp>]  Tencent image name
#   DRY_RUN      [0]                1 = ImportImage --DryRun only, no real import
#   WAIT_TIMEOUT [7200] seconds
#   PRESIGN_SECONDS [21600]  validity of the pre-signed COS URL given to ImportImage
set -euo pipefail

REGION=${REGION:-ap-singapore}
OS_TYPE=${OS_TYPE:-Redhat}
OS_VERSION=${OS_VERSION:-9}
ARCH=${ARCH:-x86_64}
BOOT_MODE=${BOOT_MODE:-Legacy BIOS}
LICENSE_TYPE=${LICENSE_TYPE:-BYOL}
COS_PREFIX=${COS_PREFIX:-images}
DRY_RUN=${DRY_RUN:-0}
WAIT_TIMEOUT=${WAIT_TIMEOUT:-7200}
META=http://metadata.tencentyun.com/latest/meta-data/cam/security-credentials

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "$(date +%T)  $*" >&2; }
need() { command -v "$1" >/dev/null || die "missing tool: $1"; }
need tccli; need jq; need curl

# coscli has no role flag, so it gets temporary role keys in a 0600 config in
# /dev/shm. The keys are held in shell variables only (not exported).
load_creds() {
  if [[ -n ${TENCENTCLOUD_SECRET_ID:-} && -n ${TENCENTCLOUD_SECRET_KEY:-} ]]; then return; fi
  local role json
  role=$(curl -fsS -m 5 "$META/") || die "no CAM role on this CVM (metadata unreachable)"
  json=$(curl -fsS -m 5 "$META/$role") || die "cannot read role credentials"
  TENCENTCLOUD_SECRET_ID=$(jq -r .TmpSecretId <<<"$json")
  TENCENTCLOUD_SECRET_KEY=$(jq -r .TmpSecretKey <<<"$json")
  TENCENTCLOUD_TOKEN=$(jq -r .Token <<<"$json")
}

cvm() { tccli cvm "$1" --use-cvm-role --region "$REGION" "${@:2}"; }

cmd_check_os() {
  local out; out=$(cvm DescribeImportImageOs)
  # Print every OS name Tencent accepts for import, with its versions.
  {
    echo "Supported OS list (ImportImageOsListSupported):"
    jq -c '.ImportImageOsListSupported // {}' <<<"$out"
    echo "OS name -> versions (ImportImageOsVersionSet):"
    jq -r '.ImportImageOsVersionSet[]? | "  \(.OsName): \((.OsVersions // []) | join(", "))"' <<<"$out"
  } >&2
  local versions
  versions=$(jq -r --arg os "$OS_TYPE" '.ImportImageOsVersionSet[]? | select(.OsName == $os) | .OsVersions[]?' <<<"$out")
  if [[ -z $versions ]]; then
    die "OS_TYPE '$OS_TYPE' is not an import OS name. Set OS_TYPE to one of the names above (exact spelling)."
  fi
  if ! grep -qxF "$OS_VERSION" <<<"$versions"; then
    die "OS_VERSION '$OS_VERSION' is not offered for '$OS_TYPE'. Offered: $(tr '\n' ' ' <<<"$versions")"
  fi
  log "OK: OS_TYPE='$OS_TYPE' OS_VERSION='$OS_VERSION' are accepted for import."
}
cos_key() { echo "$COS_PREFIX/$(basename "$1")"; }
cos_url() { echo "https://${COS_BUCKET}.cos.${REGION}.myqcloud.com/$(cos_key "$1")"; }
default_name() { local b; b=$(basename "$1" .qcow2); echo "${IMAGE_NAME:-$b-$(date +%Y%m%d%H%M)}"; }

# Writes a coscli config to $COS_CFG (0600, /dev/shm, removed on exit).
write_cos_cfg() {
  # coscli requires the config name to end in .yaml. Global var so the EXIT trap can see it.
  COS_CFG=$(mktemp --suffix=.yaml /dev/shm/coscli.XXXXXX); chmod 600 "$COS_CFG"
  trap 'rm -f "${COS_CFG:-}"' EXIT
  local cfg=$COS_CFG
  # Default: coscli uses the CVM role itself (no keys in the file).
  # COSCLI_AUTH=keys: temporary role keys, with encryption off (coscli otherwise
  # treats plain keys as encrypted and the signature fails).
  local role; role=$(curl -fsS -m 5 "$META/")
  if [[ ${COSCLI_AUTH:-role} == role ]]; then
    cat >"$cfg" <<EOF
cos:
  base:
    mode: CvmRole
    cvmrolename: ${role}
    protocol: https
  buckets:
  - name: ${COS_BUCKET}
    alias: ${COS_BUCKET}
    region: ${REGION}
    endpoint: cos.${REGION}.myqcloud.com
EOF
  else
    load_creds
    cat >"$cfg" <<EOF
cos:
  base:
    secretid: ${TENCENTCLOUD_SECRET_ID}
    secretkey: ${TENCENTCLOUD_SECRET_KEY}
    sessiontoken: ${TENCENTCLOUD_TOKEN:-}
    protocol: https
    disableencryption: "true"
  buckets:
  - name: ${COS_BUCKET}
    alias: ${COS_BUCKET}
    region: ${REGION}
    endpoint: cos.${REGION}.myqcloud.com
EOF
  fi
}

# ImportImage cannot read a private bucket from the plain object URL; it needs a
# pre-signed URL. The signature is never logged.
cos_presigned_url() {
  need coscli
  [[ -n ${COS_CFG:-} && -f $COS_CFG ]] || write_cos_cfg
  local u
  u=$(coscli signurl "cos://$COS_BUCKET/$(cos_key "$1")" --time "${PRESIGN_SECONDS:-21600}" -c "$COS_CFG" 2>/dev/null \
      | grep -o 'https://[^[:space:]]*' | head -1)
  [[ $u == https://*\?* ]] || die "could not create a pre-signed URL for $(cos_key "$1")"
  echo "$u"
}
cmd_upload() {
  local f=${1:?usage: upload <file.qcow2>}
  [[ -f $f ]] || die "file not found: $f"
  : "${COS_BUCKET:?set COS_BUCKET}"
  need coscli
  if [[ -f $f.sha256 ]]; then
    (cd "$(dirname "$f")" && sha256sum -c "$(basename "$f").sha256") || die "checksum mismatch"
  fi
  write_cos_cfg
  local cfg=$COS_CFG
  log "uploading $f -> cos://$COS_BUCKET/$(cos_key "$f")"
  # coscli writes per-file errors under ./coscli_output; keep that out of the repo.
  install -d -m 0750 /var/log/image-pipeline/coscli
  if ! (cd /var/log/image-pipeline/coscli && coscli cp "$f" "cos://$COS_BUCKET/$(cos_key "$f")" -c "$cfg"); then
    echo "---- coscli error detail ----" >&2
    latest=$(ls -td /var/log/image-pipeline/coscli/coscli_output/* 2>/dev/null | head -1)
    [[ -n $latest ]] && cat "$latest"/* >&2
    die "COS upload failed"
  fi
  log "upload done"
}

# put <local-file> <cos-key>: upload any file (used for scan reports)
cmd_put() {
  local f=${1:?usage: put <file> <cos-key>} key=${2:?usage: put <file> <cos-key>}
  [[ -f $f ]] || die "file not found: $f"
  : "${COS_BUCKET:?set COS_BUCKET}"
  need coscli
  write_cos_cfg
  install -d -m 0750 /var/log/image-pipeline/coscli
  (cd /var/log/image-pipeline/coscli && coscli cp "$f" "cos://$COS_BUCKET/$key" -c "$COS_CFG" >/dev/null) \
    || die "COS upload failed: $key"
  log "uploaded cos://$COS_BUCKET/$key"
}

# get <cos-key> <local-file>: download one object
cmd_get() {
  local key=${1:?usage: get <cos-key> <file>} f=${2:?usage: get <cos-key> <file>}
  : "${COS_BUCKET:?set COS_BUCKET}"
  need coscli
  write_cos_cfg
  install -d -m 0750 /var/log/image-pipeline/coscli
  (cd /var/log/image-pipeline/coscli && coscli cp "cos://$COS_BUCKET/$key" "$f" -c "$COS_CFG" >/dev/null) \
    || die "COS download failed: $key"
}

# presign-put <cos-key> [seconds]: print a pre-signed PUT URL for one object
# (COS signature v5, signed with the builder's temporary role keys). Lets a host
# without credentials upload exactly that object, once the URL is handed to it,
# until it expires. Keys are limited to [A-Za-z0-9._/-] so the signed path needs no
# encoding.
cmd_presign_put() {
  local key=${1:?usage: presign-put <cos-key> [seconds]} ttl=${2:-3600}
  : "${COS_BUCKET:?set COS_BUCKET}"
  need openssl
  [[ $key =~ ^[A-Za-z0-9._/-]+$ && $key != /* ]] || die "unsupported COS key: $key"
  [[ $ttl =~ ^[0-9]+$ ]] || die "seconds must be a number"
  load_creds
  local now kt signkey hsha sig
  now=$(date +%s); kt="$((now - 60));$((now + ttl))"
  signkey=$(printf '%s' "$kt" | openssl dgst -sha1 -hmac "$TENCENTCLOUD_SECRET_KEY" | awk '{print $NF}')
  # HttpString: method, path, no signed params, no signed headers
  hsha=$(printf 'put\n/%s\n\n\n' "$key" | openssl dgst -sha1 | awk '{print $NF}')
  sig=$(printf 'sha1\n%s\n%s\n' "$kt" "$hsha" | openssl dgst -sha1 -hmac "$signkey" | awk '{print $NF}')
  local q
  q=$(jq -rn --arg ak "$TENCENTCLOUD_SECRET_ID" --arg kt "$kt" --arg s "$sig" --arg t "${TENCENTCLOUD_TOKEN:-}" \
    '"q-sign-algorithm=sha1&q-ak=\($ak|@uri)&q-sign-time=\($kt|@uri)&q-key-time=\($kt|@uri)"
     + "&q-header-list=&q-url-param-list=&q-signature=\($s)"
     + (if $t != "" then "&x-cos-security-token=\($t|@uri)" else "" end)')
  echo "https://${COS_BUCKET}.cos.${REGION}.myqcloud.com/${key}?${q}"
}

cmd_import() {
  local f=${1:?usage: import <file.qcow2>}
  : "${COS_BUCKET:?set COS_BUCKET}"
  local name url; name=$(default_name "$f"); url=$(cos_presigned_url "$f")
  local args=(--Architecture "$ARCH" --OsType "$OS_TYPE" --OsVersion "$OS_VERSION"
              --ImageUrl "$url" --ImageName "$name" --BootMode "$BOOT_MODE"
              --LicenseType "$LICENSE_TYPE")
  if [[ $DRY_RUN == 1 ]]; then
    log "ImportImage DRY RUN: $name  <- ${url%%\?*}?<signature hidden>"
    local out rc=0
    out=$(cvm ImportImage "${args[@]}" --DryRun true 2>&1) || rc=$?
    echo "$out"
    if [[ $rc -eq 0 ]] || grep -q 'DryRunOperation' <<<"$out"; then
      log "DRY RUN PASSED"
    else
      die "DRY RUN FAILED (see response above)"
    fi
    return
  fi
  log "ImportImage: $name  <- ${url%%\?*}?<signature hidden>"
  cvm ImportImage "${args[@]}" | jq .
  echo "$name" >"${f}.imagename"
  log "image name saved to ${f}.imagename"
}

cmd_wait() {
  local name=${1:?usage: wait <image-name>}
  local start=$SECONDS state out id
  while :; do
    out=$(cvm DescribeImages --Filters "[{\"Name\":\"image-name\",\"Values\":[\"$name\"]}]")
    state=$(jq -r '.ImageSet[0].ImageState // "NOT_FOUND"' <<<"$out")
    id=$(jq -r '.ImageSet[0].ImageId // ""' <<<"$out")
    log "state: $state ${id:+($id)}"
    case $state in
      NORMAL) echo "$id"; return 0 ;;
      IMPORTFAILED|CREATEFAILED) jq '.ImageSet[0]' <<<"$out" >&2; die "import failed" ;;
    esac
    (( SECONDS - start > WAIT_TIMEOUT )) && die "timed out after ${WAIT_TIMEOUT}s"
    sleep 30
  done
}

cmd_run() {
  local f=${1:?usage: run <file.qcow2>}
  cmd_check_os >/dev/null
  cmd_upload "$f"
  cmd_import "$f"
  [[ $DRY_RUN == 1 ]] && return
  cmd_wait "$(cat "${f}.imagename")"
}

case ${1:-} in
  check-os) cmd_check_os ;;
  upload)   shift; cmd_upload "$@" ;;
  put)      shift; cmd_put "$@" ;;
  get)      shift; cmd_get "$@" ;;
  presign-put) shift; cmd_presign_put "$@" ;;
  import)   shift; cmd_import "$@" ;;
  wait)     shift; cmd_wait "$@" ;;
  run)      shift; cmd_run "$@" ;;
  *) sed -n '2,29p' "$0"; exit 1 ;;
esac