#!/usr/bin/env bash
# Stage 3: Red Hat Satellite registration at first boot (registration only).
# Design: docs/compliance-tracking-design.md. Owner decisions 2026-12:
#  - every instance registers at FIRST BOOT with no action by the team that launches it:
#    the Satellite name, organization and activation key are baked into the image
#    (/etc/golden-satellite-defaults.conf, 0600, from pipeline/stage3/satellite-defaults.conf;
#    golden.sh passes it in SATELLITE_DEFAULTS_B64). User data may override any value
#    (/etc/sysconfig/satellite, cloud-init write_files), e.g. a different Satellite.
#  - registration is subscription-manager + activation key. No registration token
#    (the bearer token of Satellite's "global registration" curl) is stored anywhere.
#  - no remote execution: no SSH user for Satellite, no sudo rule, no password in user data.
#  - no compliance scan or tailoring file (owner decision 2026-12: registration only).
#  - logs: /var/log/satellite-register.log (+ journal, forwarded by rsyslog to GSOC),
#    /var/log/rhsm/rhsm.log (subscription-manager).
# Environment (prepended by golden.sh): GOLD_NAME BASE_ID BASE_NAME VARIANT CIS GIT_COMMIT
#   SATELLITE_DEFAULTS_B64  SATELLITE_CA_B64 (stage3/satellite-ca.crt: the Satellite CA certificate)
#  - HTTPS only (port 443): the Satellite allows 443 and 9090, not 80. The CA certificate
#    is baked in, so the first connection is already verified (no trust-on-first-use).
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail
: "${SATELLITE_DEFAULTS_B64:?SATELLITE_DEFAULTS_B64 not set (golden.sh passes stage3/satellite-defaults.conf)}"
: "${SATELLITE_CA_B64:?SATELLITE_CA_B64 not set (golden.sh passes stage3/satellite-ca.crt)}"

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
echo "== Satellite CA certificate: /etc/golden-satellite-ca.pem"
printf '%s' "$SATELLITE_CA_B64" | base64 -d > /etc/golden-satellite-ca.pem
chmod 0644 /etc/golden-satellite-ca.pem; chown root:root /etc/golden-satellite-ca.pem
restorecon -F /etc/golden-satellite-ca.pem
openssl x509 -in /etc/golden-satellite-ca.pem -noout -subject -enddate

echo "== first-boot registration: satellite-register.service"
cat > /usr/local/sbin/satellite-register <<'EOS'
#!/bin/bash
# Register this instance to Red Hat Satellite at first boot (image pipeline,
# pipeline/stage3/25-satellite-client.sh).
# Settings: /etc/golden-satellite-defaults.conf (baked into the image), then optional
# overrides from user data in /etc/sysconfig/satellite (deleted after use):
#   SATELLITE_FQDN  SATELLITE_ORG  SATELLITE_ACTIVATION_KEY
# Log: /var/log/satellite-register.log and the journal (identifier satellite-register).
set -u
umask 027
LOG=/var/log/satellite-register.log
DEFAULTS=/etc/golden-satellite-defaults.conf
CONF=/etc/sysconfig/satellite
CA=/etc/golden-satellite-ca.pem          # baked-in Satellite CA (HTTPS from the first request)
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
    if curl -fsS -m 10 --cacert "$CA" -o /dev/null "https://$SATELLITE_FQDN/pub/" 2>/tmp/sat-curl.err; then up=1; break; fi
    # TLS failure: wrong CA or name (e.g. user data points to another Satellite); retrying will not help
    if grep -qiE 'SSL|certificate' /tmp/sat-curl.err; then fail "TLS check of https://$SATELLITE_FQDN failed: $(tr '\n' ' ' </tmp/sat-curl.err) (CA $CA does not match this Satellite)"; rm -f /tmp/sat-curl.err; return 1; fi
    [ "$i" -eq 1 ] || [ $((i % 6)) -eq 0 ] && say "waiting for $SATELLITE_FQDN (try $i/60): DNS=$(getent hosts "$SATELLITE_FQDN" | awk '{print $1}' | head -1) curl: $(tr '\n' ' ' </tmp/sat-curl.err)"
    sleep 10
  done
  rm -f /tmp/sat-curl.err
  [ "$up" -eq 1 ] || { fail "$SATELLITE_FQDN not reachable after 10 min (DNS: $(getent hosts "$SATELLITE_FQDN" | awk '{print $1}' | head -1), check private DNS zone association, CCN route, Satellite security group allows TCP 443 from this VPC)"; return 1; }
  say "Satellite reachable"

  if ! subscription-manager identity >/dev/null 2>&1; then
    curl -fsS --cacert "$CA" -o /root/katello-ca-consumer.rpm \
      "https://$SATELLITE_FQDN/pub/katello-ca-consumer-latest.noarch.rpm" || { fail "CA package download failed"; return 1; }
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

  cat > /etc/golden-satellite.conf <<EOF
SATELLITE_FQDN=$SATELLITE_FQDN
SATELLITE_ORG=$SATELLITE_ORG
EOF
  chmod 0644 /etc/golden-satellite.conf
  [ -f "$CONF" ] && { shred -u "$CONF" 2>/dev/null || rm -f "$CONF"; }
  touch "$DONE"
  say "REGISTERED to $SATELLITE_FQDN ($SATELLITE_ORG)"
  logger -t satellite-register -p daemon.notice "registered to $SATELLITE_FQDN ($SATELLITE_ORG)"

  return 0
}

main 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
EOS
chmod 0755 /usr/local/sbin/satellite-register

cat > /etc/logrotate.d/satellite-register <<'EOF'
/var/log/satellite-register.log {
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

restorecon -F /usr/local/sbin/satellite-register \
  /etc/systemd/system/satellite-register.service /etc/logrotate.d/satellite-register \
  /etc/golden-image-release /etc/golden-satellite-ca.pem
bash -n /usr/local/sbin/satellite-register
systemctl daemon-reload
systemctl enable satellite-register.service
echo "satellite client pieces installed"
