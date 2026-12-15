#!/usr/bin/env bash
# Stage 3: raw CIS L2 fixes for the golden image, applied after agents and logging are
# installed and before the scan gate (80-scan.sh). Owner decision 2026-12: raw CIS
# hardening, no exceptions where the rule can be met. Needed because the Tencent-provided
# encryption-capable base image has its own auditd.conf and no cis-instance units.
# Also installs cis-golden-boot.service for settings that change at every launch
# (Tencent sets the root password; Tencent agents create world-writable files).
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

echo "== cloud-user without sudo (sudo_remove_nopasswd)"
# The Tencent base keeps the RHEL default: cloud-init gives cloud-user
# "ALL=(ALL) NOPASSWD:ALL" (/etc/sudoers.d/90-cloud-init-users) on every new instance.
# Owner decision 2026-12-05: cloud-user exists, no sudo, no keys; admin via TAT/OrcaTerm.
# cloud.cfg.d is merged over cloud.cfg (drop-in wins), so only sudo changes here.
CI_DROPIN=/etc/cloud/cloud.cfg.d/90-golden-default-user.cfg
cat > "$CI_DROPIN" <<'EOF'
# Golden image (pipeline/stage3/45-cis-fixups.sh): cloud-user gets no sudo (CIS
# sudo_remove_nopasswd). Admin access via TAT / OrcaTerm and the OS team users.
system_info:
  default_user:
    name: cloud-user
    sudo: false
EOF
chmod 0644 "$CI_DROPIN"; restorecon -F "$CI_DROPIN"
cloud-init schema -c "$CI_DROPIN" 2>&1 || echo "WARNING: cloud-init schema check did not pass for $CI_DROPIN"
# The file cloud-init already wrote on this temp CVM (cleanup also removes it).
rm -f /etc/sudoers.d/90-cloud-init-users
visudo -c >/dev/null
nopw=$(grep -rnE '^[^#]*(NOPASSWD|!authenticate)' /etc/sudoers /etc/sudoers.d/ 2>/dev/null || true)
[ -z "$nopw" ] && echo "no active NOPASSWD rules" || { echo "active NOPASSWD rules:"; echo "$nopw"; }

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

echo "== cis-golden-boot.service (every boot)"
cat > /usr/local/sbin/cis-golden-boot <<EOS
#!/bin/bash
# Per-launch CIS settings for the golden image (image pipeline, stage3/45-cis-fixups.sh).
set -u
# Tencent sets the root password at launch: lock period after expiry (CIS)
awk -F: '\$2 ~ /^\\\$/ {print \$1}' /etc/shadow | while read -r u; do chage --inactive $INACTIVE_DAYS "\$u"; done
# Tencent first-boot setup and agents create world-writable files (/etc/uuid, agent logs)
for f in /etc/uuid /usr/local/qcloud/monitor/barad/log/* /usr/local/qcloud/monitor/barad.STARGATE/log/* /usr/local/qcloud/stargate/bin/firstRun; do
  [ -f "\$f" ] && chmod o-w "\$f"
done
exit 0
EOS
chmod 0755 /usr/local/sbin/cis-golden-boot
cat > /etc/systemd/system/cis-golden-boot.service <<'EOF'
# Per-launch CIS settings for the golden image (image pipeline).
[Unit]
Description=CIS per-launch settings (password inactivity, Tencent world-writable files)
After=cloud-final.service tat_agent.service

[Service]
Type=oneshot
ExecStart=/usr/bin/sh -c "/usr/local/sbin/cis-golden-boot"

[Install]
WantedBy=cloud-init.target
EOF
chmod 0644 /etc/systemd/system/cis-golden-boot.service
restorecon -F /usr/local/sbin/cis-golden-boot /etc/systemd/system/cis-golden-boot.service
systemctl daemon-reload
systemctl enable cis-golden-boot.service
bash -n /usr/local/sbin/cis-golden-boot
/usr/local/sbin/cis-golden-boot
echo "fixups done"
