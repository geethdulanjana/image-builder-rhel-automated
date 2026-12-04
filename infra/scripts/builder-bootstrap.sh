#!/bin/bash
# First-boot setup of the image pipeline builder (RHEL 10.2). Idempotent.
# Installs the tools the pipeline needs. No secrets are written here.
set -uo pipefail
LOG=/var/log/builder-bootstrap.log
exec >>"$LOG" 2>&1
[ -f /var/lib/builder-bootstrap.done ] && exit 0
echo "== bootstrap start $(date -u +%FT%TZ)"

dnf -y install git jq curl wget unzip tar openssl python3 python3-pip \
  openscap-scanner scap-security-guide qemu-img || echo "WARN: some dnf packages failed"

# Ansible and the Tencent CLI
python3 -m pip install --upgrade pip
python3 -m pip install ansible-core tccli certifi || echo "WARN: pip install failed"

# COSCLI: single Go binary from GitHub (NOT the unrelated "coscli" package on PyPI).
# The asset name contains the version (coscli-<VER>-linux-amd64), so it is read
# from the release's asset list. Set COSCLI_VERSION (e.g. v1.0.9) to pin.
python3 -m pip uninstall -y coscli >/dev/null 2>&1 || true
if [ -n "${COSCLI_VERSION:-}" ]; then
  REL_URL="https://api.github.com/repos/tencentyun/coscli/releases/tags/${COSCLI_VERSION}"
else
  REL_URL="https://api.github.com/repos/tencentyun/coscli/releases/latest"
fi
REL_JSON=$(curl -fsSL "$REL_URL" || true)
VER=$(jq -r '.tag_name // empty' <<<"$REL_JSON")
ASSET=$(jq -r '[.assets[].name | select(test("linux-amd64$"))][0] // empty' <<<"$REL_JSON")
[ -z "$ASSET" ] && [ -n "$VER" ] && ASSET="coscli-${VER}-linux-amd64"
if [ -n "$VER" ] && [ -n "$ASSET" ]; then
  curl -fL -o /usr/local/bin/coscli \
    "https://github.com/tencentyun/coscli/releases/download/${VER}/${ASSET}" \
    && chmod +x /usr/local/bin/coscli && coscli --version \
    || echo "WARN: coscli download failed"
else
  echo "WARN: could not resolve coscli release"
fi
# Workspace for qcow2 files and pipeline repo
install -d -m 0750 /opt/image-pipeline /opt/image-pipeline/images

# TAT agent is preinstalled on Tencent public images. Report its state.
systemctl is-active tat_agent || echo "WARN: tat_agent not active"

touch /var/lib/builder-bootstrap.done
echo "== bootstrap done $(date -u +%FT%TZ)"