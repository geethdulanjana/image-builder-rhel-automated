#!/usr/bin/env bash
# Stage 4: OpenSCAP scan gate. Runs on the temp CVM as root via TAT.
# Environment (prepended by golden.sh):
#   PROFILE      XCCDF profile id
#   DS           datastream file name in /usr/share/xml/scap/ssg/content
#   ALLOWED_B64  base64 of the allowed-failures list (rule ids, one per line)
# Fails (exit 1) if any rule fails that is not in the allowed list.
# Reports, the SCAP datastream and the SSG version stay in /root/scan (0700). golden.sh
# then runs an upload step that PUTs them to COS reports/<golden name>/ with pre-signed
# URLs (no credentials or build user on the temp CVM). 90-cleanup.sh removes /root/scan.
set -uo pipefail
OUT=/root/scan
rm -rf "$OUT"; mkdir -p "$OUT"
DSF=/usr/share/xml/scap/ssg/content/$DS
[ -f "$DSF" ] || { echo "missing $DSF"; exit 1; }

oscap xccdf eval --profile "$PROFILE" --results "$OUT/results.xml" --report "$OUT/report.html" \
  "$DSF" > "$OUT/eval.txt" 2>&1
rc=$?            # 0 = all pass, 2 = some rules failed, 1 = oscap error
if [ "$rc" -eq 1 ]; then tail -20 "$OUT/eval.txt"; echo "oscap error"; exit 1; fi

awk '/^Rule/{r=$2} /^Result/{print r, $2}' "$OUT/eval.txt" > "$OUT/results.txt"
awk '$2=="fail" || $2=="error" {print $1}' "$OUT/results.txt" | sort -u > "$OUT/failed.txt"
printf '%s' "$ALLOWED_B64" | base64 -d | sed 's/#.*//' | awk 'NF{print $1}' | sort -u > "$OUT/allowed.txt"
grep -vxFf "$OUT/allowed.txt" "$OUT/failed.txt" > "$OUT/unexpected.txt" || true

pass=$(awk '$2=="pass"' "$OUT/results.txt" | wc -l)
fail=$(wc -l < "$OUT/failed.txt")
unexp=$(wc -l < "$OUT/unexpected.txt")
{
  echo "profile=$PROFILE"
  echo "pass=$pass fail=$fail unexpected=$unexp"
  echo "failed (allowed or not):"; sed 's/^/  /' "$OUT/failed.txt"
  echo "unexpected (not in allowed list):"; sed 's/^/  /' "$OUT/unexpected.txt"
} | tee "$OUT/summary.txt"

# The exact SCAP datastream the image was scanned with (for the Satellite policy).
cp "$DSF" "$OUT/"
rpm -q scap-security-guide > "$OUT/ssg-version.txt"

[ "$unexp" -eq 0 ] || { echo "GATE FAILED: $unexp unexpected failure(s)"; exit 1; }
echo "GATE PASSED"
