#!/usr/bin/env bash
# Build the OpenSCAP tailoring file for the Satellite compliance policy from the
# golden image's written exceptions (pipeline/stage3/allowed-failures-<variant>.txt).
# Result: CIS profile minus the excepted rules, so a host that still matches the golden
# image scores 100% and any failure is drift.
#
#   bash make-tailoring.sh <cvm-l2|cvm> <datastream.xml> [out.xml]
#
# Writes the XCCDF 1.2 tailoring XML directly (no autotailor: Satellite's package lock
# blocks openscap-utils). Checks every rule id exists in the datastream; checks the
# result with "oscap info" when available.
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
grep -qF "id=\"$PROFILE\"" "$DS" || { echo "profile $PROFILE not in $DS" >&2; exit 1; }

RULES=$(curl -fsS "$REPO_RAW/pipeline/stage3/allowed-failures-$VARIANT.txt" | sed 's/#.*//' | awk 'NF{print $1}')
[ -n "$RULES" ] || { echo "allowed-failures list is empty" >&2; exit 1; }
for r in $RULES; do
  # attribute order in the datastream varies (<xccdf-1.2:Rule selected=".." id=".."), so match the id only
  grep -qF "id=\"$r\"" "$DS" || { echo "rule $r not found in $DS (SSG version mismatch?)" >&2; exit 1; }
done

NEW_ID="xccdf_org.imgpipe_profile_golden_${VARIANT//-/_}"
NOW=$(date -u +%Y-%m-%dT%H:%M:%S)
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo "<xccdf-1.2:Tailoring xmlns:xccdf-1.2=\"http://checklists.nist.gov/xccdf/1.2\" id=\"xccdf_org.imgpipe_tailoring_golden_${VARIANT//-/_}\">"
  echo "  <xccdf-1.2:benchmark href=\"$(basename "$DS")\"/>"
  echo "  <xccdf-1.2:version time=\"$NOW\">1</xccdf-1.2:version>"
  echo "  <xccdf-1.2:Profile id=\"$NEW_ID\" extends=\"$PROFILE\">"
  echo "    <xccdf-1.2:title override=\"true\">Golden image $VARIANT baseline (CIS minus written exceptions)</xccdf-1.2:title>"
  echo "    <xccdf-1.2:description override=\"true\">Generated from pipeline/stage3/allowed-failures-$VARIANT.txt. A host built from the golden image scores 100%; any failure is drift.</xccdf-1.2:description>"
  for r in $RULES; do echo "    <xccdf-1.2:select idref=\"$r\" selected=\"false\"/>"; done
  echo "  </xccdf-1.2:Profile>"
  echo "</xccdf-1.2:Tailoring>"
} > "$OUT"

echo "tailoring file: $OUT  (profile $NEW_ID extends $PROFILE)"
echo "unselected rules:"; printf '  %s\n' $RULES
if command -v oscap >/dev/null; then oscap info "$OUT" | grep -E 'Document type|Profiles|Id:' || true; fi
