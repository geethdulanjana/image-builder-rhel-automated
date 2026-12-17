#!/usr/bin/env bash
# Stage 3: auditd configuration for golden images (owner decision 2026-12).
# A full audit disk must never stop a production server, so the audit log is rotated
# and disk-space actions only log (syslog -> GSOC). Not the CIS L2 values (single /
# halt / keep_logs): exceptions E-05 and E-06, docs/PROGRESS.md.
#   max_log_file = 8 MB x num_logs = 5  -> at most ~40 MB of audit logs on disk;
#   older records are deleted locally and kept only in GSOC (rsyslog forwarding).
# The previous file is kept as /etc/audit/auditd.conf.golden-prev; if auditd does not
# accept the new file, the old one is restored and the build fails.
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail
CONF=/etc/audit/auditd.conf
NEW=$(mktemp)
cat > "$NEW" <<'EOF'
#
# This file controls the configuration of the audit daemon
# Managed by the image pipeline (pipeline/stage3/42-auditd.sh). CIS exceptions E-05/E-06:
# rotate logs, disk-space actions log to syslog (production servers must not halt).
#
local_events = yes
write_logs = yes
log_file = /var/log/audit/audit.log
log_group = root
log_format = ENRICHED
flush = INCREMENTAL_ASYNC
freq = 50
max_log_file = 8
num_logs = 5
priority_boost = 4
name_format = NONE
##name = mydomain
max_log_file_action = rotate
space_left = 75
space_left_action = email
verify_email = yes
action_mail_acct = root
admin_space_left = 50
admin_space_left_action = syslog
disk_full_action = syslog
disk_error_action = syslog
use_libwrap = yes
##tcp_listen_port = 60
tcp_listen_queue = 5
tcp_max_per_addr = 1
##tcp_client_ports = 1024-65535
tcp_client_max_idle = 0
transport = TCP
krb5_principal = auditd
##krb5_key_file = /etc/audit/audit.key
distribute_network = no
q_depth = 2000
overflow_action = SYSLOG
max_restarts = 10
plugin_dir = /etc/audit/plugins.d
end_of_event_timeout = 2
EOF

echo "== checks"
# space_left_action = email: auditd refuses the file if it cannot run sendmail
[ -x /usr/sbin/sendmail ] || [ -x /usr/lib/sendmail ] \
  || { echo "ERROR: space_left_action = email needs sendmail (postfix) in the base image"; rm -f "$NEW"; exit 1; }
rpm -q audit

# our own CIS base image had an exceptions unit (older E-05/E-06); remove it if present
if systemctl list-unit-files cis-auditd-exceptions.service >/dev/null 2>&1; then
  systemctl disable --now cis-auditd-exceptions.service 2>/dev/null || true
  rm -f /etc/systemd/system/cis-auditd-exceptions.service
  systemctl daemon-reload
fi

echo "== install $CONF"
[ -f "$CONF" ] && cp -a "$CONF" "$CONF.golden-prev"
install -m 0640 -o root -g root "$NEW" "$CONF"; rm -f "$NEW"
restorecon -F "$CONF"

echo "== reload auditd and check it accepted the file"
since=$(date '+%F %T')
service auditd reload >/dev/null 2>&1 || auditctl --signal reload
sleep 3
errs=$(journalctl -q --since "$since" -t auditd -t audit 2>/dev/null | grep -iE 'error|unknown|invalid|not supported|deprecated' || true)
if ! systemctl is-active --quiet auditd || [ -n "$errs" ]; then
  echo "auditd problem after reload:"; echo "$errs"; systemctl status auditd --no-pager 2>&1 | tail -10
  if [ -f "$CONF.golden-prev" ]; then cp -a "$CONF.golden-prev" "$CONF"; service auditd reload >/dev/null 2>&1 || true; echo "previous $CONF restored"; fi
  exit 1
fi
systemctl is-active auditd
grep -E '^(max_log_file|num_logs|max_log_file_action|space_left|admin_space_left|disk_full_action|disk_error_action) ' "$CONF"
echo "auditd configured"
