#!/usr/bin/env bash
# Stage 3: forward logs to the GSOC collector with rsyslog (InfoSec requirement,
# 2026-12). Implements InfoSec steps 1-6; step 7 (clear runtime state) is in
# 90-cleanup.sh. Validation on a test clone: docs/gsoc-logging.md.
#
# Collector: 172.29.31.11 TCP 514. Config is a drop-in; /etc/rsyslog.conf is not changed.
# Selector: *.info;authpriv.*;auth.*;cron.*;mail.none  (asterisks to be confirmed by
# InfoSec: the text received had lost them to formatting).
# Runs on the temp CVM as root via TAT. Fails the build if rsyslog is missing or the
# configuration does not validate (rsyslogd -N1).
set -euo pipefail
GSOC_TARGET=${GSOC_TARGET:-172.29.31.11}
GSOC_PORT=${GSOC_PORT:-514}
DROPIN=/etc/rsyslog.d/60-gsoc-forward.conf

echo "== STEP 1: rsyslog installed and enabled"
if ! rpm -q rsyslog >/dev/null 2>&1; then
  # The temp CVM has no package repository; rsyslog must be in the base image.
  echo "ERROR: rsyslog is not installed in the base image (no repo on the temp CVM)"
  exit 1
fi
rpm -q rsyslog
systemctl unmask rsyslog.service 2>/dev/null || true   # our CIS base image masked it
systemctl enable rsyslog.service

echo "== STEP 2: reference copy of the shipped config"
[ -e /etc/rsyslog.conf.orig ] || cp -a /etc/rsyslog.conf /etc/rsyslog.conf.orig

echo "== STEP 3: forwarding drop-in $DROPIN"
install -d -m 0755 /etc/rsyslog.d
cat > "$DROPIN" <<EOF
# Forward to GSOC log collector
# Owner: InfoSec | Managed file - do not edit by hand
# Change requests via InfoSec, not local edit.
*.info;authpriv.*;auth.*;cron.*;mail.none action(
  type="omfwd"
  target="$GSOC_TARGET"
  port="$GSOC_PORT"
  protocol="tcp"
  # Disk-assisted queue: buffers to /var/lib/rsyslog when the
  # collector is unreachable, so events survive outages.
  queue.type="LinkedList"
  queue.filename="q_gsoc"
  queue.maxDiskSpace="1g"
  queue.saveOnShutdown="on"
  # Retry indefinitely rather than discarding messages.
  action.resumeRetryCount="-1"
)
EOF

echo "== STEP 4: ownership and permissions"
chown root:root "$DROPIN"
chmod 0644 "$DROPIN"
restorecon -F "$DROPIN"
install -d -m 0700 /var/lib/rsyslog

echo "== STEP 5: validate syntax before restart (mandatory)"
out=$(rsyslogd -N1 2>&1) || { echo "$out"; echo "ERROR: rsyslog configuration invalid"; exit 1; }
echo "$out"
grep -q 'End of config validation run' <<<"$out" || { echo "ERROR: unexpected rsyslogd -N1 output"; exit 1; }
if grep -qiE 'error|warning' <<<"$out"; then echo "ERROR: rsyslogd -N1 reported errors/warnings"; exit 1; fi

echo "== STEP 6: apply and confirm"
systemctl restart rsyslog.service
systemctl is-active rsyslog.service
# The build VPC may not reach the collector; queued messages are removed in cleanup.
timeout 5 bash -c "</dev/tcp/$GSOC_TARGET/$GSOC_PORT" 2>/dev/null \
  && echo "collector $GSOC_TARGET:$GSOC_PORT reachable from the build VPC" \
  || echo "note: collector $GSOC_TARGET:$GSOC_PORT not reachable from the build VPC (expected; cleaned in 90-cleanup)"
