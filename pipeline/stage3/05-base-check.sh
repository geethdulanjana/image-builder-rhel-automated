#!/usr/bin/env bash
# Stage 3: base image check, so the golden pipeline does not depend on what a base
# image contains (our base, or a third-party base such as the Tencent
# encryption-capable image). Prints the facts that later steps rely on and fails if
# the scan gate cannot run. No build user is created: every step runs as root via
# TAT, and scan reports go to COS with pre-signed URLs.
set -euo pipefail

echo "== base image facts"
grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
for p in openscap-scanner scap-security-guide rsyslog postfix aide sudo cloud-init curl; do
  printf '  %-20s %s\n' "$p" "$(rpm -q "$p" 2>/dev/null || echo MISSING)"
done
findmnt -no SOURCE / ; lsblk -no NAME,TYPE,SIZE,MOUNTPOINTS | head -20
sshd -T 2>/dev/null | grep -iE '^(allowgroups|allowusers|permitrootlogin|passwordauthentication) ' || true
id tmpadmin 2>/dev/null && echo "  (tmpadmin from the base image; removed by 90-cleanup.sh)" || true

for p in openscap-scanner scap-security-guide curl; do
  rpm -q "$p" >/dev/null 2>&1 || { echo "ERROR: $p missing in the base image (needed for the scan gate / report upload)"; exit 1; }
done
