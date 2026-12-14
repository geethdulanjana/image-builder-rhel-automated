#!/usr/bin/env bash
# Stage 3: Red Hat Satellite client pieces for compliance tracking after distribution.
# Design: docs/compliance-tracking-design.md (owner decisions 2026-12-06):
#  - each instance registers at FIRST BOOT to the Satellite named in its user data
#    (/etc/sysconfig/satellite, written by cloud-init write_files); the image itself
#    holds no keys or passwords and stays account-neutral
#  - Satellite runs jobs over SSH as "satrex" with sudo + password (CIS kept); the
#    password arrives as a SHA-512 hash in the user data
#  - compliance: Satellite runs /usr/local/sbin/golden-compliance-scan weekly over SSH;
#    the first scan runs locally right after registration
# Environment (prepended by golden.sh): GOLD_NAME BASE_ID BASE_NAME VARIANT CIS GIT_COMMIT
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail

echo "== image identity: /etc/golden-image-release"
cat > /etc/golden-image-release <<EOF
GOLDEN_IMAGE_NAME=${GOLD_NAME:-unknown}
GOLDEN_VARIANT=${VARIANT:-unknown}
GOLDEN_CIS_PROFILE=${CIS:-unknown}
GOLDEN_BASE_IMAGE=${BASE_ID:-unknown}
GOLDEN_BASE_NAME=${BASE_NAME:-unknown}
GOLDEN_PIPELINE_COMMIT=${GIT_COMMIT:-unknown}
GOLDEN_BUILD_DATE=$(date -u +%FT%TZ)
EOF
chmod 0644 /etc/golden-image-release
cat /etc/golden-image-release

echo "== satrex: Satellite remote execution user (sudo with password)"
getent group sshusers >/dev/null || groupadd -r sshusers
id satrex >/dev/null 2>&1 || useradd -m -G sshusers -c "Satellite remote execution" satrex
# sshd must allow satrex (base images differ): warn if sshusers is not in AllowGroups
allow=$(sshd -T 2>/dev/null | awk 'tolower($1)=="allowgroups"{for(i=2;i<=NF;i++) print $i}')
if [ -n "$allow" ] && ! grep -qx sshusers <<<"$allow"; then
  echo "WARNING: sshd AllowGroups ($(echo $allow)) does not include sshusers; Satellite SSH as satrex will be refused"
fi
usermod -p '!' satrex                       # locked until first boot sets the hash
install -d -m 0700 -o satrex -g satrex /home/satrex/.ssh /var/lib/satrex-rex
restorecon -RF /home/satrex /var/lib/satrex-rex
printf '%s\n' '# Satellite remote execution (image pipeline). Sudo asks for the password (CIS).' \
  'satrex ALL=(ALL) ALL' > /etc/sudoers.d/50-satrex
chmod 0440 /etc/sudoers.d/50-satrex
visudo -cf /etc/sudoers.d/50-satrex

echo "== first-boot registration: satellite-register.service"
cat > /usr/local/sbin/satellite-register <<'EOS'
#!/bin/bash
# Register this instance to Red Hat Satellite at first boot (image pipeline,
# pipeline/stage3/25-satellite-client.sh). Input: /etc/sysconfig/satellite (0600) from
# user data:
#   SATELLITE_FQDN=satellite.example.lk
#   SATELLITE_ORG=ImagePipeline
#   SATELLITE_ACTIVATION_KEY=golden-cvm
#   SATELLITE_POLICY_ID=1
#   SATELLITE_TAILORING=tailoring-golden-cvm-l2.xml    (file under http://<fqdn>/pub/golden/)
#   SATREX_PASSWORD_HASH='$6$...'                       (openssl passwd -6)
# The file is deleted after use. Without it the service does nothing.
set -u
CONF=/etc/sysconfig/satellite
DONE=/var/lib/satellite-register.done
log() { echo "satellite-register: $*"; }
[ -f "$DONE" ] && { log "already registered"; exit 0; }
[ -s "$CONF" ] || { log "no $CONF (no Satellite user data): skipping"; exit 0; }
# shellcheck disable=SC1090
. "$CONF"
for v in SATELLITE_FQDN SATELLITE_ORG SATELLITE_ACTIVATION_KEY; do
  [ -n "${!v:-}" ] || { log "$v missing in $CONF"; exit 1; }
done

# wait for name resolution and the Satellite (up to 10 min)
for i in $(seq 1 60); do
  curl -fsS -m 10 -o /dev/null "http://$SATELLITE_FQDN/pub/" && break
  sleep 10
done

if ! subscription-manager identity >/dev/null 2>&1; then
  curl -fsS -o /root/katello-ca-consumer.rpm \
    "http://$SATELLITE_FQDN/pub/katello-ca-consumer-latest.noarch.rpm" || { log "CA download failed"; exit 1; }
  rpm -Uvh --replacepkgs /root/katello-ca-consumer.rpm && rm -f /root/katello-ca-consumer.rpm
  # image identity as host facts
  if [ -f /etc/golden-image-release ]; then
    mkdir -p /etc/rhsm/facts
    awk -F= 'BEGIN{printf "{"} NF==2{gsub(/"/,"",$2); printf "%s\"%s\":\"%s\"", (n++?",":""), tolower($1), $2} END{print "}"}' \
      /etc/golden-image-release > /etc/rhsm/facts/golden_image.facts
  fi
  subscription-manager register --org="$SATELLITE_ORG" --activationkey="$SATELLITE_ACTIVATION_KEY" \
    || { log "registration failed"; exit 1; }
fi

if [ -n "${SATREX_PASSWORD_HASH:-}" ]; then
  usermod -p "$SATREX_PASSWORD_HASH" satrex && chage -d "$(date +%F)" -m 1 -M 365 -W 7 satrex
  faillock --user satrex --reset 2>/dev/null || true
fi
if curl -fsS --cacert /etc/rhsm/ca/katello-server-ca.pem -o /home/satrex/.ssh/authorized_keys.new \
     "https://$SATELLITE_FQDN:9090/ssh/pubkey"; then
  mv -f /home/satrex/.ssh/authorized_keys.new /home/satrex/.ssh/authorized_keys
  chown satrex:satrex /home/satrex/.ssh/authorized_keys; chmod 0600 /home/satrex/.ssh/authorized_keys
  restorecon -RF /home/satrex/.ssh
else
  log "WARNING: could not fetch the Satellite SSH key"
fi

cat > /etc/golden-satellite.conf <<EOF
SATELLITE_FQDN=$SATELLITE_FQDN
SATELLITE_ORG=$SATELLITE_ORG
SATELLITE_POLICY_ID=${SATELLITE_POLICY_ID:-}
SATELLITE_TAILORING=${SATELLITE_TAILORING:-}
EOF
chmod 0644 /etc/golden-satellite.conf
shred -u "$CONF" 2>/dev/null || rm -f "$CONF"
touch "$DONE"
log "registered to $SATELLITE_FQDN ($SATELLITE_ORG)"

# first compliance scan right after registration (Satellite runs it weekly afterwards)
if [ -n "${SATELLITE_POLICY_ID:-}" ]; then
  /usr/local/sbin/golden-compliance-scan || log "WARNING: first compliance scan failed"
fi
exit 0
EOS
chmod 0755 /usr/local/sbin/satellite-register

cat > /etc/systemd/system/satellite-register.service <<'EOF'
# Register to Red Hat Satellite at first boot from user data (image pipeline).
[Unit]
Description=Register to Red Hat Satellite from user data (first boot)
After=network-online.target cloud-final.service
Wants=network-online.target
ConditionPathExists=!/var/lib/satellite-register.done

[Service]
Type=oneshot
ExecStart=/usr/bin/sh -c "/usr/local/sbin/satellite-register"
TimeoutStartSec=1800

[Install]
WantedBy=cloud-init.target
EOF
chmod 0644 /etc/systemd/system/satellite-register.service

echo "== compliance scan: /usr/local/sbin/golden-compliance-scan"
cat > /usr/local/sbin/golden-compliance-scan <<'EOS'
#!/bin/bash
# OpenSCAP scan against the golden baseline (CIS profile + golden tailoring) and upload
# of the ARF report to Satellite (image pipeline, pipeline/stage3/25-satellite-client.sh).
# Run by Satellite remote execution (weekly) and once after registration.
# Config: /etc/golden-satellite.conf (written at registration), /etc/golden-image-release.
set -u
. /etc/golden-satellite.conf
. /etc/golden-image-release
[ -n "${SATELLITE_POLICY_ID:-}" ] || { echo "no SATELLITE_POLICY_ID"; exit 1; }
VARIANT_ID=$(echo "${GOLDEN_VARIANT:-cvm-l2}" | tr '-' '_')
TAILORING=${SATELLITE_TAILORING:-tailoring-golden-${GOLDEN_VARIANT:-cvm-l2}.xml}
PROFILE=xccdf_org.imgpipe_profile_golden_$VARIANT_ID
DS=/usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml
W=/var/lib/golden-compliance
install -d -m 0700 "$W"
curl -fsS -o "$W/tailoring.xml" "http://$SATELLITE_FQDN/pub/golden/$TAILORING" || { echo "tailoring download failed"; exit 1; }
oscap xccdf eval --tailoring-file "$W/tailoring.xml" --profile "$PROFILE" \
  --results-arf "$W/arf.xml" "$DS" > "$W/scan.txt" 2>&1
rc=$?
[ "$rc" -eq 1 ] && { tail -5 "$W/scan.txt"; echo "oscap error"; exit 1; }
echo "pass=$(grep -cP '^Result\s+pass' "$W/scan.txt") fail=$(grep -cP '^Result\s+fail' "$W/scan.txt")"
grep -B3 -P '^Result\s+fail' "$W/scan.txt" | grep '^Title' | sed 's/^Title\s*/  FAIL: /'
python3 -c "import bz2,sys;open(sys.argv[2],'wb').write(bz2.compress(open(sys.argv[1],'rb').read()))" \
  "$W/arf.xml" "$W/arf.xml.bz2"
code=$(curl -sS -o "$W/upload.txt" -w '%{http_code}' \
  --cert /etc/pki/consumer/cert.pem --key /etc/pki/consumer/key.pem \
  --cacert /etc/rhsm/ca/katello-server-ca.pem \
  -H 'Content-Type: text/xml' -H 'Content-Encoding: x-bzip2' \
  --data-binary @"$W/arf.xml.bz2" "https://$SATELLITE_FQDN:9090/compliance/arf/$SATELLITE_POLICY_ID")
echo "upload: HTTP $code $(cat "$W/upload.txt" 2>/dev/null)"
rm -f "$W/arf.xml" "$W/arf.xml.bz2"
[ "$code" = 200 ]
EOS
chmod 0755 /usr/local/sbin/golden-compliance-scan

restorecon -F /usr/local/sbin/satellite-register /usr/local/sbin/golden-compliance-scan \
  /etc/systemd/system/satellite-register.service /etc/golden-image-release /etc/sudoers.d/50-satrex
systemctl daemon-reload
systemctl enable satellite-register.service
echo "satellite client pieces installed"
