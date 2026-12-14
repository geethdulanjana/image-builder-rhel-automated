#!/usr/bin/env bash
# Stage 3: disk layout for the golden image (50 GB system disk).
# 1. Grow the LVM partition and physical volume to the full disk.
# 2. Extend /, /var and /var/log to the agreed sizes (owner decision 2026-12-05):
#      /  12 GiB   /var  14 GiB   /var/log  8 GiB   (others unchanged)
# 3. Install grow-rootvg.service: on later boots, a larger disk grows the PV and the
#    new space stays free in the volume group (teams use lvextend -r).
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail

cat > /usr/local/sbin/grow-rootvg <<'EOF'
#!/bin/bash
# Grow the LVM partition and PV to the disk size. New space stays free in the VG.
# Managed by the image pipeline (pipeline/stage3/10-disk.sh).
set -u
PV=$(pvs --noheadings -o pv_name 2>/dev/null | awk 'NR==1{print $1}')
[ -n "$PV" ] || exit 0
DEV=$(readlink -f "$PV")
DISK=/dev/$(lsblk -no pkname "$DEV" | head -1)
PART=$(cat "/sys/class/block/$(basename "$DEV")/partition")
growpart "$DISK" "$PART" >/dev/null 2>&1   # exit 1 means already full size
pvresize "$PV" >/dev/null
exit 0
EOF
chmod 0755 /usr/local/sbin/grow-rootvg
restorecon -F /usr/local/sbin/grow-rootvg

cat > /etc/systemd/system/grow-rootvg.service <<'EOF'
# Grow the root volume group's partition to the disk size at boot.
# Managed by the image pipeline (pipeline/stage3/10-disk.sh).
[Unit]
Description=Grow root VG partition to disk size (new space stays free)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/grow-rootvg

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/grow-rootvg.service
restorecon -F /etc/systemd/system/grow-rootvg.service
systemctl daemon-reload
systemctl enable grow-rootvg.service

echo "== grow partition and PV"
/usr/local/sbin/grow-rootvg
pvs; vgs

echo "== extend logical volumes"
for spec in /:12 /var:14 /var/log:8; do
  mnt=${spec%%:*}; gib=${spec##*:}
  src=$(findmnt -no SOURCE "$mnt" 2>/dev/null || true)
  # base images differ (e.g. third-party base without our LVM layout): skip what is not an LV
  if [ -z "$src" ] || ! lvs "$src" >/dev/null 2>&1; then
    echo "$mnt: not a separate LVM volume ($src), skipped"; continue
  fi
  cur=$(lvs --noheadings --units b --nosuffix -o lv_size "$src" | tr -d ' ')
  want=$((gib * 1024 * 1024 * 1024))
  if [ "$cur" -lt "$want" ]; then
    echo "extend $mnt ($src) to ${gib}G"
    lvextend -r -L "${gib}G" "$src"
  else
    echo "$mnt already ${cur} bytes (>= ${gib}G)"
  fi
done
vgs
df -h / /var /var/log /var/log/audit /home /tmp /var/tmp
