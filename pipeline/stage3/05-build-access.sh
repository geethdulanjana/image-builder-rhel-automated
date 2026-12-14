#!/usr/bin/env bash
# Stage 3: temporary build access, so the golden pipeline does not depend on what a
# base image contains (our base bakes tmpadmin; a third-party base such as the Tencent
# encryption-capable image may not). Ensures:
#   - user tmpadmin with the pipeline public key (TMPADMIN_PUBKEY, prepended by golden.sh),
#     used by the builder to copy scan reports over SSH; removed by 90-cleanup.sh
#   - group sshusers exists (used by satrex, 25-satellite-client.sh)
#   - tmpadmin is in every group sshd allows (AllowGroups), so SSH works whatever the
#     base image configured
# Also prints the facts that later steps rely on. Runs on the temp CVM as root via TAT.
set -euo pipefail
: "${TMPADMIN_PUBKEY:?TMPADMIN_PUBKEY not set}"

echo "== base image facts"
grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
for p in openscap-scanner scap-security-guide rsyslog postfix aide sudo cloud-init; do
  printf '  %-20s %s\n' "$p" "$(rpm -q "$p" 2>/dev/null || echo MISSING)"
done
findmnt -no SOURCE / ; lsblk -no NAME,TYPE,SIZE,MOUNTPOINTS | head -20
sshd -T 2>/dev/null | grep -iE '^(allowgroups|allowusers|permitrootlogin|passwordauthentication) ' || true

echo "== group sshusers"
getent group sshusers >/dev/null || groupadd -r sshusers
getent group sshusers

echo "== tmpadmin (temporary build user)"
id tmpadmin >/dev/null 2>&1 || useradd -m -c "temporary image build user" tmpadmin
groups=$(sshd -T 2>/dev/null | awk 'tolower($1)=="allowgroups"{for(i=2;i<=NF;i++) print $i}' | sort -u | tr '\n' ',' | sed 's/,$//')
[ -n "$groups" ] && usermod -aG "$groups" tmpadmin
if sshd -T 2>/dev/null | grep -qi '^allowusers '; then
  echo "WARNING: sshd AllowUsers is set; tmpadmin may not be allowed to log in"
fi
install -d -m 0700 -o tmpadmin -g tmpadmin /home/tmpadmin/.ssh
printf '%s\n' "$TMPADMIN_PUBKEY" > /home/tmpadmin/.ssh/authorized_keys
chown tmpadmin:tmpadmin /home/tmpadmin/.ssh/authorized_keys
chmod 0600 /home/tmpadmin/.ssh/authorized_keys
restorecon -RF /home/tmpadmin/.ssh
id tmpadmin

for p in openscap-scanner scap-security-guide; do
  rpm -q "$p" >/dev/null 2>&1 || { echo "ERROR: $p missing in the base image (needed for the scan gate)"; exit 1; }
done
