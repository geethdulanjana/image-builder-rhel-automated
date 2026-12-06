#!/usr/bin/env bash
# Install the TEST Red Hat Satellite (evaluation) on the Satellite CVM.
# Registration + compliance only (no content sync). Run ONCE as root, interactively
# (OrcaTerm), because it asks for your Red Hat credentials. Runbook: docs/satellite-test.md
#
#   bash install-satellite.sh
#
# Prompts: Red Hat org ID + activation key (console.redhat.com > Inventory > Activation
# keys), Satellite admin password. Nothing secret is written to disk or logs.
set -euo pipefail
FQDN=${FQDN:-satellite-imgpipe.dialog.lk}
ORG=${ORG:-ImagePipeline}
LOC=${LOC:-ap-singapore}
DATA_DEV=${DATA_DEV:-/dev/vdb}
LOG=/root/install-satellite.log
exec > >(tee -a "$LOG") 2>&1
say() { echo "== $(date -u +%T) $*"; }

say "1. hostname and local name resolution (installer needs forward + reverse)"
IP=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
hostnamectl set-hostname "$FQDN"
grep -q " $FQDN" /etc/hosts || echo "$IP $FQDN ${FQDN%%.*}" >> /etc/hosts
# keep cloud-init from resetting the hostname on reboot
printf 'preserve_hostname: true\n' > /etc/cloud/cloud.cfg.d/99-satellite-hostname.cfg
hostname -f; getent hosts "$IP"

say "2. data disk for /var/lib/pulp and the database"
if [ -b "$DATA_DEV" ] && ! blkid "$DATA_DEV" >/dev/null 2>&1; then
  mkfs.xfs -q "$DATA_DEV"
  mkdir -p /var/lib/pulp
  echo "UUID=$(blkid -s UUID -o value "$DATA_DEV") /var/lib/pulp xfs defaults 0 0" >> /etc/fstab
  systemctl daemon-reload; mount /var/lib/pulp; restorecon -R /var/lib/pulp
fi
df -h /var/lib/pulp || true

say "3. register this server to Red Hat (Satellite evaluation subscription)"
if ! subscription-manager identity >/dev/null 2>&1; then
  read -rp "Red Hat organization ID: " RH_ORG
  read -rsp "Red Hat activation key (input hidden): " RH_AK; echo
  # Tencent public images use Tencent's own repos; switch to Red Hat CDN for Satellite.
  mkdir -p /root/tencent-repos-backup && mv /etc/yum.repos.d/*.repo /root/tencent-repos-backup/ 2>/dev/null || true
  subscription-manager register --org="$RH_ORG" --activationkey="$RH_AK"
  unset RH_AK
fi
# Cloud images that use the vendor's repos often set manage_repos = 0, which hides all
# Red Hat CDN repos (repos --list is empty). Turn repo management on.
subscription-manager config --rhsm.manage_repos=1
subscription-manager refresh
echo "repos offered to this org: $(subscription-manager repos --list 2>/dev/null | grep -c 'Repo ID')"
SATREPO=$(subscription-manager repos --list 2>/dev/null | awk '/Repo ID:.*satellite-6\.[0-9]+-for-rhel-9-x86_64-rpms/{print $3}' | sort -V | tail -1)
[ -n "$SATREPO" ] || { echo "No satellite-6.x-for-rhel-9 repo in this subscription. Is the Satellite evaluation attached to the org?"; exit 1; }
VER=${SATREPO#satellite-}; VER=${VER%%-for-*}
say "Satellite version: $VER"
subscription-manager repos --disable='*' \
  --enable=rhel-9-for-x86_64-baseos-rpms --enable=rhel-9-for-x86_64-appstream-rpms \
  --enable="satellite-$VER-for-rhel-9-x86_64-rpms" --enable="satellite-maintenance-$VER-for-rhel-9-x86_64-rpms"

say "4. packages"
# A newly activated subscription reaches the Red Hat CDN path by path; until then some
# repos answer 403. Wait (up to 30 min) until every enabled repo downloads.
REPOS="rhel-9-for-x86_64-baseos-rpms rhel-9-for-x86_64-appstream-rpms satellite-$VER-for-rhel-9-x86_64-rpms satellite-maintenance-$VER-for-rhel-9-x86_64-rpms"
for i in $(seq 1 30); do
  bad=""
  dnf -q clean all >/dev/null 2>&1
  for r in $REPOS; do dnf -q makecache --repo "$r" >/dev/null 2>&1 || bad="$bad $r"; done
  [ -z "$bad" ] && break
  echo "not yet available (HTTP 403 while the subscription propagates):$bad; retry in 60s ($i/30)"
  subscription-manager refresh >/dev/null 2>&1 || true
  sleep 60
done
[ -z "$bad" ] || { echo "repos still failing after 30 min:$bad"; exit 1; }
# Single package downloads can still fail (403 while propagating, network); retry.
retry_dnf() {
  local n
  for n in 1 2 3 4 5; do
    dnf -y "$@" && return 0
    echo "dnf $* failed (attempt $n/5); retry in 60s"
    dnf -q clean packages >/dev/null 2>&1; sleep 60
  done
  return 1
}
retry_dnf upgrade || { echo "dnf upgrade failed 5 times"; exit 1; }
retry_dnf install satellite chrony || { echo "installing satellite failed 5 times"; exit 1; }
systemctl enable --now chronyd
if systemctl is-active -q firewalld; then
  firewall-cmd --permanent --add-port={80,443,8443,9090,1883}/tcp && firewall-cmd --reload
fi

say "5. satellite-installer (OpenSCAP plugin, pull-mode remote execution)"
read -rsp "New Satellite admin password (input hidden): " ADMIN_PW; echo
satellite-installer --scenario satellite \
  --foreman-initial-organization "$ORG" \
  --foreman-initial-location "$LOC" \
  --foreman-initial-admin-username admin \
  --foreman-initial-admin-password "$ADMIN_PW" \
  --enable-foreman-plugin-openscap \
  --enable-foreman-proxy-plugin-openscap \
  --foreman-proxy-plugin-remote-execution-script-mode pull-mqtt
unset ADMIN_PW

say "done. UI: https://$FQDN (admin). Next: upload the manifest (runbook step 4)."
