#!/usr/bin/env bash
# Build the OpenSCAP tailoring file for the Satellite compliance policy from the
# golden image's written exceptions (pipeline/stage3/allowed-failures-<variant>.txt).
# Result: CIS profile minus the excepted rules, so a host that still matches the golden
# image scores 100% and any failure is drift.
#
#   bash make-tailoring.sh <cvm-l2|cvm> <datastream.xml> [out.xml]
#
# Needs: autotailor (package openscap-utils), curl. Runs on the Satellite (or any RHEL).
set -euo pipefail
VARIANT=${1:?usage: $0 <cvm-l2|cvm> <datastream.xml> [out.xml]}
DS=${2:?usage: $0 <cvm-l2|cvm> <datastream.xml> [out.xml]}
OUT=${3:-tailoring-golden-$VARIANT.xml}
REPO_RAW=${REPO_RAW:-https://raw.githubusercontent.com/geethdulanjana/image-builder-rhel-automated/main}

case $VARIANT in
  cvm-l2) PROFILE=xccdf_org.ssgproject.content_profile_cis ;;
  cvm)    PROFILE=xccdf_org.ssgproject.content_profile_cis_server_l1 ;;
  *) echo "variant must be cvm-l2 or cvm" >&2; exit 2 ;;
esac
[ -f "$DS" ] || { echo "missing $DS" >&2; exit 1; }
command -v autotailor >/dev/null || dnf -y install openscap-utils

ALLOWED=$(mktemp)
curl -fsS "$REPO_RAW/pipeline/stage3/allowed-failures-$VARIANT.txt" | sed 's/#.*//' | awk 'NF{print $1}' > "$ALLOWED"
[ -s "$ALLOWED" ] || { echo "allowed-failures list is empty" >&2; exit 1; }

args=()
while read -r rule; do args+=(--unselect "$rule"); done < "$ALLOWED"
autotailor --id-namespace org.imgpipe \
  --tailored-profile-id "xccdf_org.imgpipe_profile_golden_${VARIANT//-/_}" \
  --title "Golden image $VARIANT baseline (CIS minus written exceptions)" \
  "${args[@]}" -o "$OUT" "$DS" "$PROFILE"
rm -f "$ALLOWED"

echo "tailoring file: $OUT"
echo "unselected rules:"; grep -o 'idref="[^"]*" selected="false"' "$OUT" | sed 's/^/  /'
grep -o 'Profile id="[^"]*"' "$OUT"
