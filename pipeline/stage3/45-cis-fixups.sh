#!/usr/bin/env bash
# Stage 3: raw CIS L2 fixes for the golden image, applied after agents and logging are
# installed and before the scan gate (80-scan.sh). Owner decision 2026-12: raw CIS
# hardening, no exceptions where the rule can be met. Needed because the Tencent-provided
# encryption-capable base image has its own auditd.conf and no cis-instance units.
# Also installs cis-golden-boot.service + .timer for settings that change after launch
# (root password, cloud-user dot files, agent logs, launch-time installer files).
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail
INACTIVE_DAYS=30   # CIS: lock accounts <= 45 days after password expiry

echo "== auditd: CIS values (raw, no exceptions)"
CONF=/etc/audit/auditd.conf
setkv() {   # setkv key value
  if grep -qiE "^\s*$1\s*=" "$CONF"; then sed -i -E "s|^\s*$1\s*=.*|$1 = $2|I" "$CONF"; else echo "$1 = $2" >> "$CONF"; fi
}
setkv space_left_action email
setkv action_mail_acct root
setkv admin_space_left_action single
setkv disk_full_action halt
setkv disk_error_action syslog
setkv max_log_file_action keep_logs
# our own CIS base image had an exceptions unit (E-05/E-06); remove it if present
if systemctl list-unit-files cis-auditd-exceptions.service >/dev/null 2>&1; then
  systemctl disable --now cis-auditd-exceptions.service 2>/dev/null || true
  rm -f /etc/systemd/system/cis-auditd-exceptions.service
fi
grep -E '^(space_left|admin_space_left|disk_full|disk_error|max_log_file|num_logs|action_mail_acct)' "$CONF"
auditctl --signal reload 2>/dev/null || true

echo "== password inactivity (accounts_set_post_pw_existing)"
useradd -D -f "$INACTIVE_DAYS"
awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do chage --inactive "$INACTIVE_DAYS" "$u"; echo "  $u: inactive $INACTIVE_DAYS"; done

echo "== NOPASSWD sudo rules: approved accounts only (exception E-09)"
# The scan gate allows sudo_remove_nopasswd (E-09: cloud-user and the OS team users have
# passwordless sudo as full admins for now). This check keeps the exception narrow: the
# build fails if any other account, group (%...) or Defaults line skips the sudo password.
# OS team admins come from /etc/golden-admin-users (written by 30-users.sh).
NOPASSWD_ALLOWED="cloud-user $(cat /etc/golden-admin-users 2>/dev/null | tr '\n' ' ')"
bad=0
while IFS= read -r hit; do
  [ -n "$hit" ] || continue
  text=${hit#*:}; text=${text#*:}        # grep -rn output: file:line:text
  who=$(awk '{print $1}' <<<"$text")
  if [[ " $NOPASSWD_ALLOWED " == *" $who "* ]]; then echo "  allowed (E-09): $hit"
  else echo "  NOT ALLOWED: $hit"; bad=1; fi
done <<<"$(grep -rnE '^[[:space:]]*[^#[:space:]].*(NOPASSWD|!authenticate)' /etc/sudoers /etc/sudoers.d/ 2>/dev/null || true)"
[ "$bad" -eq 0 ] || { echo "ERROR: passwordless sudo for an account outside E-09 ($NOPASSWD_ALLOWED)"; exit 1; }

echo "== installer leftovers in /tmp, /var/tmp (Tencent image build)"
rm -rf /tmp/Software-Install-Scripts /tmp/ydeye_install.log
for d in /tmp /var/tmp; do find "$d" -xdev \( -nouser -o -nogroup \) -print -exec rm -rf {} + 2>/dev/null || true; done

echo "== files owned by a missing user or group -> root"
for m in $(findmnt -lno TARGET -t xfs,ext4); do
  find "$m" -xdev \( -nouser -o -nogroup \) -print -exec chown root:root {} + 2>/dev/null || true
done

echo "== world-writable files -> remove o+w"
for m in $(findmnt -lno TARGET -t xfs,ext4); do
  find "$m" -xdev -type f -perm -0002 -print -exec chmod o-w {} + 2>/dev/null || true
done

echo "== /etc/skel init files 0640 (file_permission_user_init_files for users created later)"
# cloud-init creates cloud-user from /etc/skel at every first boot.
find /etc/skel -maxdepth 1 -type f -name '.*' -exec chmod u-s,g-wx,o-rwx {} + -print

echo "== cis-golden-boot.service (every boot) + cis-golden-boot.timer (every 15 min)"
# Settings Tencent or its agents change after the image is built:
#   - Tencent sets the root password at launch          -> password inactivity
#   - cloud-init creates cloud-user at first boot         -> home init file modes
#   - Cloud Monitor (barad) recreates its logs as 0666    -> world-writable files
#   - a launch-time installer unpacks /tmp/Software-Install-Scripts owned by uid 501
#                                                         -> unowned files
# The agents keep running after boot, so a timer repeats the fix (scans between two
# runs can still see a freshly rotated log).
{
  printf '#!/bin/bash\n'
  printf '# Per-launch CIS settings for the golden image (image pipeline, stage3/45-cis-fixups.sh).\n'
  printf 'INACTIVE_DAYS=%s\n' "$INACTIVE_DAYS"
  cat <<'EOS'
set -u
# password inactivity for every account with a password (Tencent sets root's at launch)
awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do
  [ "$(chage -l "$u" | awk -F': ' '/^Password inactive/{print $2}')" = "$INACTIVE_DAYS" ] || chage --inactive "$INACTIVE_DAYS" "$u"
done
# interactive users' dot files: 0740 or stricter
getent passwd | awk -F: '$3>=1000 && $3<65534 && $7 !~ /(nologin|false)$/ {print $6}' | while read -r h; do
  [ -d "$h" ] && find "$h" -maxdepth 1 -type f -name '.*' -perm /7037 -exec chmod u-s,g-wx,o-rwx {} +
done
# world-writable files from Tencent first boot and agents
chmod o-w /etc/uuid 2>/dev/null
for d in /usr/local/qcloud /var/log; do
  [ -d "$d" ] && find "$d" -xdev -type f -perm -0002 -exec chmod o-w {} +
done
# files without a known owner left in temporary directories by launch-time installers
for d in /tmp /var/tmp; do
  find "$d" -xdev \( -nouser -o -nogroup \) -exec chown -h root:root {} + 2>/dev/null
done
exit 0
EOS
} > /usr/local/sbin/cis-golden-boot
chmod 0755 /usr/local/sbin/cis-golden-boot
cat > /etc/systemd/system/cis-golden-boot.service <<'EOF'
# Per-launch CIS settings for the golden image (image pipeline, stage3/45-cis-fixups.sh).
[Unit]
Description=CIS settings Tencent and its agents change after launch
After=cloud-final.service tat_agent.service

[Service]
Type=oneshot
ExecStart=/usr/bin/sh -c "/usr/local/sbin/cis-golden-boot"

[Install]
WantedBy=cloud-init.target
EOF
cat > /etc/systemd/system/cis-golden-boot.timer <<'EOF'
# Repeat the CIS per-launch settings: Tencent agents keep creating files after boot.
[Unit]
Description=Repeat CIS per-launch settings every 15 minutes

[Timer]
OnBootSec=10min
OnUnitActiveSec=15min
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/cis-golden-boot.service /etc/systemd/system/cis-golden-boot.timer
restorecon -F /usr/local/sbin/cis-golden-boot /etc/systemd/system/cis-golden-boot.service /etc/systemd/system/cis-golden-boot.timer
systemctl daemon-reload
systemctl enable cis-golden-boot.service cis-golden-boot.timer
bash -n /usr/local/sbin/cis-golden-boot
/usr/local/sbin/cis-golden-boot
echo "fixups done"