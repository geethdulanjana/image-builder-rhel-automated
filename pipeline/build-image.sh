#!/usr/bin/env bash
# Build a RHEL image with the hosted Red Hat Image Builder API.
#
#   export RH_OFFLINE_TOKEN=...        # https://access.redhat.com/management/api
#   export TMPADMIN_SSH_KEY="ssh-ed25519 AAAA..."   # dry-run login user (optional)
#   export TMPADMIN_PW_HASH='$6$...'                # from: openssl passwd -6 (optional)
#   export GRUB2_PW_HASH='grub.pbkdf2.sha512...'    # from: grub2-mkpasswd-pbkdf2 (optional)
#
#   ./build-image.sh render  request-rhel9-tke.json       # show final request (secrets masked)
#   ./build-image.sh build   request-rhel9-tke.json [outdir]
#   ./build-image.sh status  <compose-id>
#   ./build-image.sh schema  [Customizations|Distributions|User|...]
set -euo pipefail

API="https://console.redhat.com/api/image-builder/v1"
SSO="https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for t in curl jq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done

# Access tokens are short-lived, so fetch a fresh one per call.
token() {
  : "${RH_OFFLINE_TOKEN:?set RH_OFFLINE_TOKEN first}"
  curl -fsS "$SSO" -d grant_type=refresh_token -d client_id=rhsm-api \
       -d refresh_token="$RH_OFFLINE_TOKEN" | jq -r .access_token
}

# api METHOD PATH [curl args]; prints the body, shows the error body on HTTP >= 400
api() {
  local method=$1 path=$2; shift 2
  local out code
  out=$(mktemp)
  code=$(curl -sS -o "$out" -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer $(token)" -H "Content-Type: application/json" \
    "$@" "$API$path")
  if [[ $code -ge 400 ]]; then
    echo "HTTP $code from $path:" >&2; cat "$out" >&2; echo >&2
    rm -f "$out"; return 1
  fi
  cat "$out"; rm -f "$out"
}

# Fill placeholders, then send file bodies base64-encoded (the Red Hat Akamai filter
# blocks script/config text):
#   "data": "@file:<path>"        -> contents of pipeline/files/<path>
#   "data": "__GRUB2_USER_CFG__"  -> GRUB2_PASSWORD=$GRUB2_PW_HASH (entry dropped if unset)
#   users[0]                      -> TMPADMIN_SSH_KEY / TMPADMIN_PW_HASH (user dropped if no key)
render() {
  local req rel
  req=$(cat "$1")
  while IFS= read -r rel; do
    [[ -n $rel ]] || continue
    [[ -f $DIR/files/$rel ]] || { echo "render: missing pipeline/files/$rel" >&2; return 1; }
    req=$(jq --arg p "@file:$rel" --rawfile c "$DIR/files/$rel" \
      '.customizations.files |= map(if .data == $p then .data = $c else . end)' <<<"$req")
  done < <(jq -r '.customizations.files[]?.data | select(type == "string" and startswith("@file:")) | ltrimstr("@file:")' <<<"$req")

  if [[ -z ${GRUB2_PW_HASH:-} ]] && jq -e '[.customizations.files[]?.data] | index("__GRUB2_USER_CFG__")' <<<"$req" >/dev/null; then
    echo "WARNING: GRUB2_PW_HASH not set; building without a GRUB password" >&2
  fi

  jq --arg key "${TMPADMIN_SSH_KEY:-}" --arg pw "${TMPADMIN_PW_HASH:-}" --arg grub "${GRUB2_PW_HASH:-}" '
    (if .customizations.files then
       .customizations.files |= map(
         if .data == "__GRUB2_USER_CFG__" then
           (if $grub == "" then empty else .data = "GRUB2_PASSWORD=\($grub)\n" end)
         else . end)
       | .customizations.files |= map(
           if (.data | type) == "string" and (.data_encoding // "plain") == "plain"
           then .data |= @base64 | .data_encoding = "base64" else . end)
     else . end)
    | if $key == "" then del(.customizations.users)
      else .customizations.users[0].ssh_key = $key
         | (if $pw == "" then del(.customizations.users[0].password)
            else .customizations.users[0].password = $pw end)
      end' <<<"$req"
}

# Shows the final request with file bodies decoded; password and GRUB hash masked.
cmd_render() {
  render "${1:?usage: $0 render <request.json>}" \
    | jq '(.customizations.users[]? | .password) |= (if . then "***" else . end)
          | (.customizations.files[]? | select(.data_encoding == "base64") | .data) |= @base64d
          | (.customizations.files[]? | select(.path == "/etc/default/grub-cis-user.cfg") | .data) |= "GRUB2_PASSWORD=***"'
}
cmd_build() {
  local tpl=${1:?usage: $0 build <request.json> [outdir]} out=${2:-./output}
  mkdir -p "$out"
  REQ_FILE=$(mktemp); trap 'rm -f "${REQ_FILE:-}"' EXIT
  local req=$REQ_FILE
  render "$tpl" > "$req"

  local id; id=$(api POST /compose --data @"$req" | jq -r .id)
  echo "Compose started: $id"

  local resp st
  while :; do
    resp=$(api GET "/composes/$id")
    st=$(jq -r '.image_status.status' <<<"$resp")
    echo "$(date +%T)  status: $st"
    case $st in
      success) break ;;
      failure) jq '.image_status' <<<"$resp" >&2; exit 1 ;;
    esac
    sleep 30
  done

  local name url
  name=$(jq -r '.request.image_name // empty' <<<"$resp"); name=${name:-$id}
  url=$(jq -r '.image_status.upload_status.options.url' <<<"$resp")
  echo "Downloading image..."
  curl -fL --progress-bar -o "$out/$name.qcow2" "$url"
  ( cd "$out" && sha256sum "$name.qcow2" | tee "$name.qcow2.sha256" )
  echo "Done: $out/$name.qcow2   (compose id: $id)"
}

cmd_status() { api GET "/composes/${1:?usage: $0 status <compose-id>}" | jq '.image_status'; }

cmd_schema() {
  curl -fsS "$API/openapi.json" \
    | jq --arg c "${1:-Customizations}" '.components.schemas[$c]'
}

case "${1:-}" in
  render) shift; cmd_render "$@" ;;
  build)  shift; cmd_build  "$@" ;;
  status) shift; cmd_status "$@" ;;
  schema) shift; cmd_schema "$@" ;;
  *) sed -n '2,12p' "${BASH_SOURCE[0]}"; exit 1 ;;
esac
