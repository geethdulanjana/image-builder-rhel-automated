#!/usr/bin/env bash
# Stage 3: no default cloud-init login user (owner decision 2026-12-05).
# Admin access is through TAT / OrcaTerm passwordless login only (CAM-controlled, E-04);
# OS team members log in with their own keys (30-users.sh, later).
# cloud-init normally creates "cloud-user" from cloud.cfg (users: [default]). This
# override stops that on every instance. The Tencent launch key pair still lands in
# root's authorized_keys, but CIS blocks root SSH, so it cannot be used to log in.
# Runs on the temp CVM as root via TAT. Idempotent.
set -euo pipefail
cat > /etc/cloud/cloud.cfg.d/90-no-default-user.cfg <<'EOF'
# No default login user (image pipeline, pipeline/stage3/12-no-default-user.sh).
# Admin access: TAT / OrcaTerm passwordless login. OS team: own users and keys.
users: []
EOF
chmod 0644 /etc/cloud/cloud.cfg.d/90-no-default-user.cfg
restorecon -F /etc/cloud/cloud.cfg.d/90-no-default-user.cfg
cloud-init schema --system >/dev/null 2>&1 && echo "cloud-init config valid" || echo "WARNING: cloud-init schema check reported issues"
cat /etc/cloud/cloud.cfg.d/90-no-default-user.cfg