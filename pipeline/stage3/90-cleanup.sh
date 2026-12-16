#!/usr/bin/env bash
# Stage 4: remove instance identity and build traces before the snapshot.
# Runs on the temp CVM as root via TAT, after the scan gate passed.
set -uo pipefail
echo "== temporary build user"
# The golden pipeline no longer uses tmpadmin (all steps run as root via TAT), but our
# own base image bakes it in (Stage 1). Remove it if present; end any session first,
# since userdel refuses while one runs. Fail hard if the user survives (it has the
# pipeline key and a sudo password).
if id tmpadmin >/dev/null 2>&1; then
  loginctl terminate-user tmpadmin 2>/dev/null || true
  pkill -KILL -u tmpadmin 2>/dev/null || true
  sleep 3
  userdel -r -f tmpadmin || echo "userdel returned $?"
fi
if id tmpadmin >/dev/null 2>&1 || [ -e /home/tmpadmin ]; then
  echo "ERROR: tmpadmin still present after cleanup"; exit 1
fi
echo "tmpadmin removed"
rm -f /etc/sudoers.d/90-cloud-init-users

echo "== per-instance login state"
# cloud-user was created by cloud-init on the temp CVM; remove it so cloud-init
# creates it fresh on every instance (no keys from the build).
if id cloud-user >/dev/null 2>&1; then
  loginctl terminate-user cloud-user 2>/dev/null || true
  pkill -KILL -u cloud-user 2>/dev/null || true
  sleep 1
  userdel -r -f cloud-user || echo "userdel cloud-user returned $?"
fi
id cloud-user >/dev/null 2>&1 && { echo "ERROR: cloud-user still present"; exit 1; }
echo "cloud-user removed (recreated by cloud-init at first boot)"
# Tencent writes the launch key pair into root's authorized_keys; drop the temp CVM key.
rm -f /root/.ssh/authorized_keys
# The OS team admins (30-users.sh, /etc/golden-admin-users) keep their baked-in keys.
leftover=$(find /home /root -name authorized_keys -size +0 2>/dev/null)
for u in $(cat /etc/golden-admin-users 2>/dev/null); do
  h=$(getent passwd "$u" | cut -d: -f6)
  [ -n "$h" ] && leftover=$(grep -vxF "$h/.ssh/authorized_keys" <<<"$leftover" || true)
done
[ -z "$leftover" ] || { echo "ERROR: authorized_keys left: $leftover"; exit 1; }
echo "no authorized_keys left in /home or /root except the OS team admins: $(cat /etc/golden-admin-users 2>/dev/null | tr '\n' ' ')"

echo "== Satellite / subscription state (instances register at first boot)"
subscription-manager unregister >/dev/null 2>&1 || true
subscription-manager clean >/dev/null 2>&1 || true
rm -rf /etc/pki/consumer/* /etc/rhsm/facts/golden_image.facts
rm -f /etc/sysconfig/satellite /etc/golden-satellite.conf /var/lib/satellite-register.done
rm -rf /var/lib/golden-compliance /var/lib/satrex-rex/*
# build-time logs of the Satellite pieces; the baked defaults (/etc/golden-satellite-defaults.conf) stay
rm -f /var/log/satellite-register.log* /var/log/golden-compliance-scan.log* /var/log/rhsm/rhsm.log*
usermod -p '!' satrex 2>/dev/null || true
: > /home/satrex/.ssh/authorized_keys 2>/dev/null || true
# Only when the Satellite step ran (golden.sh SKIP_STEPS may skip 25-satellite-client).
if [ -f /etc/systemd/system/satellite-register.service ]; then
  systemctl is-enabled satellite-register.service >/dev/null 2>&1 || { echo "ERROR: satellite-register.service not enabled"; exit 1; }
fi

echo "== agent identities"
# Deep Security / SOC agents: reset per vendor instructions here (see 20-agents.sh).

echo "== cloud-init and per-instance state"
cloud-init clean --logs --seed
rm -f /etc/ssh/ssh_host_*
truncate -s 0 /etc/machine-id
rm -f /var/lib/systemd/random-seed /etc/uuid

echo "== rsyslog runtime state (InfoSec GSOC step 7)"
# Clones must not inherit the journal cursor or queued messages (duplicates / gaps at GSOC).
systemctl stop rsyslog.service 2>/dev/null || true
rm -f /var/lib/rsyslog/q_gsoc* /var/lib/rsyslog/imjournal.state
left=$(ls /var/lib/rsyslog/ 2>/dev/null | grep -E '^q_gsoc|^imjournal\.state$' || true)
[ -z "$left" ] || { echo "ERROR: rsyslog state left: $left"; exit 1; }

echo "== logs, history, temp files"
rm -rf /root/scan /root/.bash_history /tmp/* /tmp/.[!.]* /var/tmp/* /var/tmp/.[!.]* 2>/dev/null
find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*-[0-9]*' \) -delete
find /var/log -type f -exec truncate -s 0 {} +
journalctl --rotate >/dev/null 2>&1; journalctl --vacuum-time=1s >/dev/null 2>&1
dnf clean all >/dev/null 2>&1

echo "== AIDE database (last, so it matches the golden image)"
aide --init >/dev/null && mv -f /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.gz && echo "aide db created"
sync
echo "cleanup done"
