#!/usr/bin/env bash
# Stage 3: Red Hat Satellite client pieces for registration and compliance tracking.
# Design: docs/compliance-tracking-design.md. Owner decisions 2026-12:
#  - every instance registers at FIRST BOOT with no action by the team that launches it:
#    the Satellite name, organization and activation key are baked into the image
#    (/etc/golden-satellite-defaults.conf, 0600, from pipeline/stage3/satellite-defaults.conf;
#    golden.sh passes it in SATELLITE_DEFAULTS_B64). User data may override any value
#    (/etc/sysconfig/satellite, cloud-init write_files), e.g. a different Satellite.
#  - registration is subscription-manager + activation key. No registration token
#    (the bearer token of Satellite's "global registration" curl) is stored anywhere.
#  - Satellite runs jobs over SSH as "satrex" with sudo + password (CIS kept); the
#    password arrives as a SHA-512 hash in the user data (optional; without it satrex
#    stays locked and remote execution does not work).
#  - compliance: Satellite runs /usr/local/sbin/golden-compliance-scan weekly over SSH;
#    the first scan runs locally right after registration.
#  - logs: /var/log/satellite-register.log (+ journal, forwarded by rsyslog to GSOC),
#    /var/log/golden-compliance-scan.log, /var/log/rhsm/rhsm.log (subscription-manager).
# Environment (prepended by golden.sh): GOLD_NAME BASE_ID BASE_NAME VARIANT CIS GIT_COMMIT
#   SATELLITE_DEFAULTS_B64
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail
: "${SATELLITE_DEFAULTS_B64:?SATELLITE_DEFAULTS_B64 not set (golden.sh passes stage3/satellite-defaults.conf)}"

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

echo "== Satellite defaults: /etc/golden-satellite-defaults.conf"
printf '%s' "$SATELLITE_DEFAULTS_B64" | base64 -d > /etc/golden-satellite-defaults.conf
chmod 0600 /etc/golden-satellite-defaults.conf; chown root:root /etc/golden-satellite-defaults.conf
restorecon -F /etc/golden-satellite-defaults.conf
# print without the activation key
sed -E 's/^(SATELLITE_ACTIVATION_KEY=).*/\1<hidden>/' /etc/golden-satellite-defaults.conf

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
# pipeline/stage3/25-satellite-client.sh).
# Settings: /etc/golden-satellite-defaults.conf (baked into the image), then optional
# overrides from user data in /etc/sysconfig/satellite (deleted after use):
#   SATELLITE_FQDN  SATELLITE_ORG  SATELLITE_ACTIVATION_KEY  SATELLITE_POLICY_ID
#   SATELLITE_TAILORING  SATREX_PASSWORD_HASH='$6$...'   (openssl passwd -6)
# Log: /var/log/satellite-register.log and the journal (identifier satellite-register).
set -u
umask 027
LOG=/var/log/satellite-register.log
DEFAULTS=/etc/golden-satellite-defaults.conf
CONF=/etc/sysconfig/satellite
DONE=/var/lib/satellite-register.done

say()  { echo "$(date -u +%FT%TZ) satellite-register: $*"; }
fail() { say "FAILED: $*"; logger -t satellite-register -p daemon.err "FAILED: $*" 2>/dev/null; return 1; }

main() {
  [ -f "$DONE" ] && { say "already registered"; return 0; }
  say "start (image: $(grep -s '^GOLDEN_IMAGE_NAME=' /etc/golden-image-release | cut -d= -f2), host: $(hostname))"
  # shellcheck disable=SC1090
  [ -s "$DEFAULTS" ] && . "$DEFAULTS"
  # shellcheck disable=SC1090
  [ -s "$CONF" ] && { say "user data overrides found in $CONF"; . "$CONF"; }
  for v in SATELLITE_FQDN SATELLITE_ORG SATELLITE_ACTIVATION_KEY; do
    [ -n "${!v:-}" ] || { fail "$v is not set (no $DEFAULTS and no user data)"; return 1; }
  done
  say "Satellite $SATELLITE_FQDN, organization $SATELLITE_ORG, activation key $SATELLITE_ACTIVATION_KEY"

  # wait for name resolution and the Satellite (up to 10 min)
  up=0
  for i in $(seq 1 60); do
    if curl -fsS -m 10 -o /dev/null "http://$SATELLITE_FQDN/pub/" 2>/tmp/sat-curl.err; then up=1; break; fi
    [ "$i" -eq 1 ] || [ $((i % 6)) -eq 0 ] && say "waiting for $SATELLITE_FQDN (try $i/60): DNS=$(getent hosts "$SATELLITE_FQDN" | awk '{print $1}' | head -1) curl: $(tr '\n' ' ' </tmp/sat-curl.err)"
    sleep 10
  done
  rm -f /tmp/sat-curl.err
  [ "$up" -eq 1 ] || { fail "$SATELLITE_FQDN not reachable after 10 min (DNS: $(getent hosts "$SATELLITE_FQDN" | awk '{print $1}' | head -1), check private DNS zone association, CCN route, Satellite security group)"; return 1; }
  say "Satellite reachable"

  if ! subscription-manager identity >/dev/null 2>&1; then
    curl -fsS -o /root/katello-ca-consumer.rpm \
      "http://$SATELLITE_FQDN/pub/katello-ca-consumer-latest.noarch.rpm" || { fail "CA package download failed"; return 1; }
    rpm -Uvh --replacepkgs /root/katello-ca-consumer.rpm && rm -f /root/katello-ca-consumer.rpm
    # image identity as host facts
    if [ -f /etc/golden-image-release ]; then
      mkdir -p /etc/rhsm/facts
      awk -F= 'BEGIN{printf "{"} NF==2{gsub(/"/,"",$2); printf "%s\"%s\":\"%s\"", (n++?",":""), tolower($1), $2} END{print "}"}' \
        /etc/golden-image-release > /etc/rhsm/facts/golden_image.facts
    fi
    reg=0
    for i in 1 2 3; do
      if subscription-manager register --org="$SATELLITE_ORG" --activationkey="$SATELLITE_ACTIVATION_KEY"; then reg=1; break; fi
      say "registration attempt $i/3 failed"; sleep 30
    done
    [ "$reg" -eq 1 ] || { say "last lines of /var/log/rhsm/rhsm.log:"; tail -15 /var/log/rhsm/rhsm.log 2>/dev/null; fail "subscription-manager register failed (organization or activation key wrong, or host limit reached)"; return 1; }
  fi
  subscription-manager identity 2>&1 | sed 's/^/  /'

  if [ -n "${SATREX_PASSWORD_HASH:-}" ]; then
    usermod -p "$SATREX_PASSWORD_HASH" satrex && chage -d "$(date +%F)" -m 1 -M 365 -W 7 satrex
    faillock --user satrex --reset 2>/dev/null || true
    say "satrex password set from user data"
  else
    say "no SATREX_PASSWORD_HASH in user data: satrex stays locked (remote execution will not work)"
  fi
  if curl -fsS --cacert /etc/rhsm/ca/katello-server-ca.pem -o /home/satrex/.ssh/authorized_keys.new \
       "https://$SATELLITE_FQDN:9090/ssh/pubkey"; then
    mv -f /home/satrex/.ssh/authorized_keys.new /home/satrex/.ssh/authorized_keys
    chown satrex:satrex /home/satrex/.ssh/authorized_keys; chmod 0600 /home/satrex/.ssh/authorized_keys
    restorecon -RF /home/satrex/.ssh
    say "Satellite SSH key installed for satrex"
  else
    say "WARNING: could not fetch the Satellite SSH key (port 9090 blocked?)"
  fi

  cat > /etc/golden-satellite.conf <<EOF
SATELLITE_FQDN=$SATELLITE_FQDN
SATELLITE_ORG=$SATELLITE_ORG
SATELLITE_POLICY_ID=${SATELLITE_POLICY_ID:-}
SATELLITE_TAILORING=${SATELLITE_TAILORING:-}
EOF
  chmod 0644 /etc/golden-satellite.conf
  [ -f "$CONF" ] && { shred -u "$CONF" 2>/dev/null || rm -f "$CONF"; }
  touch "$DONE"
  say "REGISTERED to $SATELLITE_FQDN ($SATELLITE_ORG)"
  logger -t satellite-register -p daemon.notice "registered to $SATELLITE_FQDN ($SATELLITE_ORG)"

  # first compliance scan right after registration (Satellite runs it weekly afterwards)
  if [ -n "${SATELLITE_POLICY_ID:-}" ]; then
    /usr/local/sbin/golden-compliance-scan || say "WARNING: first compliance scan failed (see /var/log/golden-compliance-scan.log)"
  else
    say "no SATELLITE_POLICY_ID: first compliance scan skipped"
  fi
  return 0
}

main 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
EOS
chmod 0755 /usr/local/sbin/satellite-register

cat > /etc/logrotate.d/satellite-register <<'EOF'
/var/log/satellite-register.log /var/log/golden-compliance-scan.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    create 0640 root root
}
EOF
chmod 0644 /etc/logrotate.d/satellite-register

cat > /etc/systemd/system/satellite-register.service <<'EOF'
# Register to Red Hat Satellite at first boot (image pipeline). Settings are baked into
# the image; user data may override them. Log: /var/log/satellite-register.log
[Unit]
Description=Register to Red Hat Satellite (first boot)
After=network-online.target cloud-final.service
Wants=network-online.target
ConditionPathExists=!/var/lib/satellite-register.done
StartLimitIntervalSec=3h
StartLimitBurst=3

[Service]
Type=oneshot
SyslogIdentifier=satellite-register
ExecStart=/usr/bin/sh -c "/usr/local/sbin/satellite-register"
TimeoutStartSec=1800
# a failed registration (Satellite not reachable yet) is retried twice more
Restart=on-failure
RestartSec=120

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
# Log: /var/log/golden-compliance-scan.log (summary also to syslog -> GSOC).
set -u
umask 027
LOG=/var/log/golden-compliance-scan.log
note() { echo "$(date -u +%FT%TZ) golden-compliance-scan: $*" | tee -a "$LOG"; logger -t golden-compliance-scan "$*" 2>/dev/null; }
. /etc/golden-satellite.conf
. /etc/golden-image-release
[ -n "${SATELLITE_POLICY_ID:-}" ] || { note "no SATELLITE_POLICY_ID"; exit 1; }
VARIANT_ID=$(echo "${GOLDEN_VARIANT:-cvm-l2}" | tr '-' '_')
TAILORING=${SATELLITE_TAILORING:-tailoring-golden-${GOLDEN_VARIANT:-cvm-l2}.xml}
PROFILE=xccdf_org.imgpipe_profile_golden_$VARIANT_ID
DS=/usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml
W=/var/lib/golden-compliance
install -d -m 0700 "$W"
curl -fsS -o "$W/tailoring.xml" "http://$SATELLITE_FQDN/pub/golden/$TAILORING" || { note "tailoring download failed ($TAILORING)"; exit 1; }
oscap xccdf eval --tailoring-file "$W/tailoring.xml" --profile "$PROFILE" \
  --results-arf "$W/arf.xml" "$DS" > "$W/scan.txt" 2>&1
rc=$?
[ "$rc" -eq 1 ] && { tail -5 "$W/scan.txt" | tee -a "$LOG"; note "oscap error"; exit 1; }
pass=$(grep -cP '^Result\s+pass' "$W/scan.txt"); fail=$(grep -cP '^Result\s+fail' "$W/scan.txt")
note "scan done: pass=$pass fail=$fail (profile $PROFILE)"
grep -B3 -P '^Result\s+fail' "$W/scan.txt" | grep '^Title' | sed 's/^Title\s*/  FAIL: /' | tee -a "$LOG"
python3 -c "import bz2,sys;open(sys.argv[2],'wb').write(bz2.compress(open(sys.argv[1],'rb').read()))" \
  "$W/arf.xml" "$W/arf.xml.bz2"
code=$(curl -sS -o "$W/upload.txt" -w '%{http_code}' \
  --cert /etc/pki/consumer/cert.pem --key /etc/pki/consumer/key.pem \
  --cacert /etc/rhsm/ca/katello-server-ca.pem \
  -H 'Content-Type: text/xml' -H 'Content-Encoding: x-bzip2' \
  --data-binary @"$W/arf.xml.bz2" "https://$SATELLITE_FQDN:9090/compliance/arf/$SATELLITE_POLICY_ID")
note "upload to Satellite: HTTP $code $(cat "$W/upload.txt" 2>/dev/null)"
rm -f "$W/arf.xml" "$W/arf.xml.bz2"
[ "$code" = 200 ]
EOS
chmod 0755 /usr/local/sbin/golden-compliance-scan

restorecon -F /usr/local/sbin/satellite-register /usr/local/sbin/golden-compliance-scan \
  /etc/systemd/system/satellite-register.service /etc/logrotate.d/satellite-register \
  /etc/golden-image-release /etc/sudoers.d/50-satrex
bash -n /usr/local/sbin/satellite-register
bash -n /usr/local/sbin/golden-compliance-scan
systemctl daemon-reload
systemctl enable satellite-register.service
echo "satellite client pieces installed"
